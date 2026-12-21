import CryptoKit
import Foundation
import Security

public enum SiteTLS {
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    private static func regularData(_ file: URL) -> Data? {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let length = info.fileSize, (1...65536).contains(length),
              let data = try? Data(contentsOf: file), data.count == length else { return nil }
        return data
    }

    private static func certificate(_ file: URL) -> SecCertificate? {
        guard let data = regularData(file), let pem = String(data: data, encoding: .ascii) else { return nil }
        let lines = pem.split(whereSeparator: \.isNewline)
        guard lines.count > 2, lines.first == "-----BEGIN CERTIFICATE-----",
              lines.last == "-----END CERTIFICATE-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    private static func valid(_ leaf: SecCertificate, for host: String, anchor: SecCertificate? = nil) -> Bool {
        var result: SecTrust?
        let policy = SecPolicyCreateSSL(true, host as CFString)
        guard SecTrustCreateWithCertificates(leaf, policy, &result) == errSecSuccess, let trust = result,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        if let anchor {
            guard SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        }
        guard SecTrustEvaluateWithError(trust, nil) else { return false }
        guard let anchor else { return true }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { return false }
        return chain.count == 2 && CFEqual(chain[1], anchor)
    }

    private static func checkedLeaf(host: String, runtime: URL, caRoot: URL?) -> SecCertificate? {
        guard Site.validHost(host) else { return nil }
        let folder = runtime.appendingPathComponent("certificates/" + host.lowercased())
        let ca = caRoot ?? home.appendingPathComponent("Library/Application Support/mkcert")
        guard let root = certificate(ca.appendingPathComponent("rootCA.pem")),
              let leaf = certificate(folder.appendingPathComponent("cert.pem")),
              let values = SecCertificateCopyValues(leaf, nil, nil) as? [String: [String: Any]],
              let rootValues = SecCertificateCopyValues(root, nil, nil) as? [String: [String: Any]]
        else { return nil }
        // kSecPropertyKeyLabel is stable across locales; kSecPropertyKeyLocalizedLabel is for UI.
        let value = kSecPropertyKeyValue as String, label = kSecPropertyKeyLabel as String
        let now = Date().timeIntervalSinceReferenceDate
        func organization(_ fields: [String: [String: Any]]) -> String? {
            let names = fields[kSecOIDX509V1SubjectName as String]?[value] as? [[String: Any]]
            return names?.first { $0[label] as? String == kSecOIDOrganizationName as String }?[value] as? String
        }
        // mkcert leaves have no Basic Constraints extension and cannot sign other certificates.
        guard organization(rootValues) == "mkcert development CA",
              organization(values) == "mkcert development certificate",
              values[kSecOIDBasicConstraints as String] == nil,
              let usage = values[kSecOIDKeyUsage as String]?[value] as? NSNumber,
              usage.intValue & 0x20 == 0,
              let start = values[kSecOIDX509V1ValidityNotBefore as String]?[value] as? Double, start <= now,
              let end = values[kSecOIDX509V1ValidityNotAfter as String]?[value] as? Double, now < end,
              let names = values[kSecOIDSubjectAltName as String]?[value] as? [[String: Any]] else { return nil }
        let entries = names.filter { $0[label] as? String != "Critical" }
        guard entries.count == 1, entries[0][label] as? String == "DNS Name",
              (entries[0][value] as? String)?.lowercased() == host.lowercased(),
              valid(leaf, for: host, anchor: root),
              let key = SecCertificateCopyKey(leaf),
              let publicBytes = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let pem = regularData(folder.appendingPathComponent("key.pem")),
              let text = String(data: pem, encoding: .ascii),
              let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: text),
              privateKey.publicKey.x963Representation == publicBytes else { return nil }
        return leaf
    }

    public static func isTrusted(host: String, runtime: URL) -> Bool {
        guard let leaf = checkedLeaf(host: host, runtime: runtime, caRoot: nil) else { return false }
        return valid(leaf, for: host)
    }

    public static func reusable(host: String, runtime: URL, caRoot: URL?) -> Bool {
        checkedLeaf(host: host, runtime: runtime, caRoot: caRoot) != nil
    }

    public static func trustCommand(host: String, runtime: URL) throws -> Command {
        try trustCommand(host: host, runtime: runtime, caRoot: nil)
    }

    static func trustCommand(host: String, runtime: URL, caRoot: URL?) throws -> Command {
        guard let leaf = checkedLeaf(host: host, runtime: runtime, caRoot: caRoot) else {
            throw Problem(tr("站点证书无效，请先重新启动 HTTP 服务。",
                             "Invalid site certificate. Restart the HTTP service first."))
        }
        // Changing trust replaces all constraints on this certificate in the target domain.
        for domain in [SecTrustSettingsDomain.user, .admin, .system] {
            var existing: CFArray?
            let status = SecTrustSettingsCopyTrustSettings(leaf, domain, &existing)
            guard status == errSecItemNotFound || status == errSecNoTrustSettings else {
                throw Problem(tr("无法安全更新现有证书信任设置，已停止操作。",
                                 "Cannot safely change existing certificate trust settings."))
            }
        }
        let der = SecCertificateCopyData(leaf) as Data
        let login = home.appendingPathComponent("Library/Keychains/login.keychain-db")
        // Pass a snapshot of the single validated public certificate. A later replacement
        // of cert.pem must never change the certificate approved by the user.
        let script = #"""
        set -eu
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        umask 077
        dir=$(/usr/bin/mktemp -d /private/tmp/dbbrew-tls.XXXXXXXX)
        trap '/bin/rm -f "$dir/site.der"; /bin/rmdir "$dir"' EXIT
        printf '%s' "$1" | /usr/bin/openssl base64 -d -A > "$dir/site.der"
        /usr/bin/security add-trusted-cert -r trustAsRoot -p ssl -k "$2" "$dir/site.der"
        """#
        return Command(URL(fileURLWithPath: "/bin/sh"), ["-c", script, "dbbrew-tls", der.base64EncodedString(), login.path])
    }
}
