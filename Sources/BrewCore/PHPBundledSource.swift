import CryptoKit
import Foundation

/// An exact PHP release, kept in memory only for this installation. Unlike
/// PECL archives these sources are authenticated by the PHP release digest.
public struct PHPBundledSource: Sendable {
    static let names = ["shmop", "sysvsem", "sysvshm", "sysvmsg", "calendar", "ftp", "soap", "bz2"]
    static let limit = 64 * 1024 * 1024
    public let version: String
    let data: Data

    private init(version: String, data: Data) {
        self.version = version
        self.data = data
    }

    public static func missing(version: String, loaded: [String: String], managed: [PECLConfiguration.Entry]) -> [String] {
        guard PHPRelease.valid(version) else { return [] }
        // Leave intentionally disabled entries under the user's control.
        let present = Set(loaded.keys.map { $0.lowercased() } + managed.map(\.id))
        return names.filter { !present.contains($0) }
    }

    public static func load(version: String, network: BrewNetwork) async throws -> Self {
        let cache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Homebrew/downloads")
        return try await load(version: version, network: network, cache: cache) { archive in
            try await RemoteVersions.phpSource(archive, network: network)
        }
    }

    static func load(version: String, network: BrewNetwork, cache: URL,
                     download: (PHPSourceArchive) async throws -> Data) async throws -> Self {
        let format: PHPSourceArchive.Format = version == PHPRelease.legacyVersion ? .gz : .xz
        guard let archive = PHPSourceArchive(urlString: "https://www.php.net/distributions/php-\(version).tar.\(format.rawValue)")
        else { throw PHPRelease.unavailable(version) }
        let checksum = try await PHPRelease.checksum(for: version, network: network, format: format)
        func verified(_ data: Data) -> Bool {
            data.count <= limit && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == checksum
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        let suffix = "--php-\(version).tar.\(format.rawValue)"
        for file in files where file.lastPathComponent.hasSuffix(suffix) {
            try Task.checkCancellation()
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize, size <= limit,
                  let data = try? Data(contentsOf: file), verified(data) else { continue }
            return Self(version: version, data: data)
        }
        let data = try await download(archive)
        guard verified(data) else {
            throw Problem(tr("PHP \(version) 源码 SHA-256 校验失败。", "PHP \(version) source checksum mismatch."))
        }
        return Self(version: version, data: data)
    }

    public func build(_ name: String, prefix: URL, brew: Brew, directory: URL, log: URL) async throws -> [PECLModule] {
        guard Self.names.contains(name) else { throw PECLBuild.invalidArchive }
        let options: [String]
        switch name {
        case "bz2": options = ["--with-bz2=" + (try PECLBuild.toolchain().sdk) + "/usr"]
        case "ftp": options = ["--enable-ftp", "--with-ftp-ssl"]
        default: options = ["--enable-" + name]
        }
        let tools = try PECLLibraries(package: name, version: version, options: options, brew: brew, phpPrefix: prefix)
        guard tools.missing.isEmpty else {
            let names = tools.missing.joined(separator: ", ")
            throw Problem(tr("请先安装编译依赖 \(names)。", "Install the required build tools first: \(names)."))
        }
        let modules = try await PECLBuild.build(input: .bundled(self), package: name, version: version, prefix: prefix,
            brew: brew, directory: directory, options: options, log: log, dependencyPrefixes: tools.prefixes,
            extensionIncludes: [], loadedModules: [])
        guard modules.count == 1, modules.first?.file.lastPathComponent == name + ".so" else {
            throw PECLBuild.invalidArchive
        }
        return modules
    }
}
