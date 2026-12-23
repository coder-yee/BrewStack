import Foundation

/// Additional SDK checks and fixed Homebrew mappings. Configuration values can
/// select a feature or an existing prefix but never supply a formula name.
enum PECLExtraLibraries {
    struct Requirement {
        let name: String
        let header: String
        let libraries: [String]
        let option: String?
        let alternatives: [String]
        let otherHeaders: [String]
        let tools: [String]
        let allowSDK: Bool

        init(_ name: String, _ header: String, _ libraries: [String], _ option: String? = nil,
             alternatives: [String] = [], otherHeaders: [String] = [], tools: [String] = [], allowSDK: Bool = false) {
            self.name = name
            self.header = header
            self.libraries = libraries
            self.option = option
            self.alternatives = alternatives
            self.otherHeaders = otherHeaders
            self.tools = tools
            self.allowSDK = allowSDK
        }
    }

    static func requirements(package: String, version: String, flags: [String: String]) -> [Requirement] {
        func enabled(_ key: String, default fallback: Bool = false) -> Bool {
            guard let value = flags[key] else { return fallback }
            return !["no", "false", "0", "auto", "autodetect", "bundled"].contains(value.lowercased())
        }
        func icu(_ option: String) -> Requirement {
            Requirement("icu4c@79", "include/unicode/utypes.h", ["icuuc", "icui18n"], option,
                        alternatives: ["icu4c@78", "icu4c@77", "icu4c@76", "icu4c"])
        }
        switch package.lowercased() {
        case "uv":
            return [Requirement("libuv", "include/uv.h", ["uv"], "with-uv")]
        case "gnupg":
            return [Requirement("gpgme", "include/gpgme.h", ["gpgme"], "with-gnupg",
                                otherHeaders: ["include/gpgme/gpgme.h"])]
        case "pecl_http":
            // The optional /usr probes in package.xml are not requests to
            // install every client, compression and IDN implementation.
            var result = [Requirement]()
            if flags["with-http-zlib-dir"] != "no" {
                result.append(Requirement("zlib", "include/zlib.h", ["z"], "with-http-zlib-dir", allowSDK: true))
            }
            let optional = [
                Requirement("curl", "include/curl/curl.h", ["curl"], "with-http-libcurl-dir",
                            allowSDK: FileManager.default.isExecutableFile(atPath: "/usr/bin/curl-config")),
                Requirement("libevent", "include/event2/event.h", ["event"], "with-http-libevent-dir",
                            alternatives: ["dbbrew-libevent@2.1.13"]),
                Requirement("libidn2", "include/idn2.h", ["idn2"], "with-http-libidn2-dir"),
                Requirement("libidn", "include/idna.h", ["idn"], "with-http-libidn-dir"),
                Requirement("brotli", "include/brotli/encode.h", ["brotlienc", "brotlidec"], "with-http-libbrotli-dir"),
                icu("with-http-libicu-dir")
            ]
            result += optional.filter { item in item.option.map { enabled($0) } ?? false }
            return result
        case "oauth":
            // This configure script supports --with-curl, not a prefix option.
            guard enabled("with-curl") else { return [] }
            return [Requirement("curl", "include/curl/easy.h", ["curl"],
                                allowSDK: version == "2.0.10" && flags["with-curl"] == "yes")]
        case "imap":
            // PECL 1.x enables Kerberos by default. Check the external c-client
            // SDK first so no standalone Kerberos install is proposed without it.
            return enabled("with-kerberos", default: version.hasPrefix("1.")) ?
                [Requirement("krb5", "include/krb5.h", ["krb5", "gssapi_krb5"])] : []
        case "intl":
            return [icu("with-icu-dir")]
        case "idn":
            return [Requirement("libidn", "include/idna.h", ["idn"], "with-idn")]
        case "leveldb":
            return [Requirement("leveldb", "include/leveldb/c.h", ["leveldb"], "with-leveldb")]
        case "libevent":
            return [Requirement("libevent", "include/event.h", ["event"], "with-libevent")]
        case "tidy":
            return [Requirement("tidy-html5", "include/tidy/tidy.h", ["tidy"], "with-tidy",
                                otherHeaders: ["include/tidy.h"], allowSDK: true)]
        case "xmldiff":
            return [Requirement("libxml2", "include/libxml2/libxml/parser.h", ["xml2"], "with-libxml-dir",
                                tools: ["bin/xml2-config"], allowSDK: FileManager.default.isExecutableFile(atPath: "/usr/bin/xml2-config"))]
        case "yac":
            return enabled("with-system-lz4") ? [Requirement("lz4", "include/lz4.h", ["lz4"])] : []
        default:
            return []
        }
    }

    // Neither the c-client SDK nor libmcrypt currently has a Homebrew core
    // formula. Honour explicit prefixes, then check local installation layouts.
    // Report a missing SDK before offering any unrelated Homebrew installs.
    @discardableResult
    static func verifySDK(package: String, flags: [String: String], brew: Brew) throws -> String? {
        let key = package.lowercased()
        guard key == "imap" || key == "mcrypt" else { return nil }
        let option = "with-" + key
        let imap = key == "imap"
        let headers = imap
            ? ["include/c-client", "include/imap", "include", "imap", "c-client", ""].flatMap { folder in
                ["c-client.h", "rfc822.h"].map { folder.isEmpty ? $0 : folder + "/" + $0 }
            }
            : ["include/mcrypt.h"]
        let sdk = imap ? "IMAP c-client" : "libmcrypt"
        let supplied = flags[option].flatMap { $0.hasPrefix("/") ? $0 : nil }
        let roots = supplied.map { [$0] } ?? [brew.prefix.path, "/usr/local", "/usr", "/opt/homebrew"] +
            (imap ? ["imap-uw", "uw-imap", "c-client"] : ["libmcrypt", "mcrypt"])
                .map { brew.prefix.appendingPathComponent("opt/" + $0).path }
        for root in roots {
            let folder = URL(fileURLWithPath: root, isDirectory: true)
            guard headers.contains(where: { relative in
                let file = folder.appendingPathComponent(relative).resolvingSymlinksInPath()
                return FileManager.default.isReadableFile(atPath: file.path) &&
                    (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }) else { continue }
            return supplied == nil ? "--\(option)=\(root)" : nil
        }
        let example = supplied ?? "/path/to/" + (imap ? "c-client" : "libmcrypt")
        throw Problem(tr("找不到 \(sdk) 开发头文件。请在编译选项中指定安装目录，例如 --\(option)=\(example)。",
                         "Missing \(sdk) headers. Set the installation prefix in Configure Options, e.g. --\(option)=\(example)."))
    }
}
