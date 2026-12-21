import Foundation

/// Parse only official distribution URLs. Never interpolate a pasted URL into Ruby.
public struct PHPSourceArchive: Equatable, Sendable {
    public let version: String
    let format: Format
    enum Format: String, Sendable { case gz, xz, bz2 }
    public var formula: String { "php@" + version }
    public var urlString: String { "https://www.php.net/distributions/php-\(version).tar.\(format.rawValue)" }

    public init?(urlString: String) {
        guard let match = urlString.wholeMatch(of: #/https:\/\/(?:www\.)?php\.net\/distributions\/php-([0-9.]{5,12})\.tar\.(gz|xz|bz2)/#),
              PHPRelease.valid(String(match.1)), let format = Format(rawValue: String(match.2)) else { return nil }
        version = String(match.1)
        self.format = format
    }
}

/// Only a PHP version and an archive digest may cross the metadata boundary.
/// URLs and Ruby statements are generated from fixed templates.
enum PHPRelease {
    // Official tar.xz digests from https://www.php.net/releases/index.php?json&version=...
    static let checksums = [
        "7.4.33": "924846abf93bc613815c55dd3f5809377813ac62a9ec4eb3778675b82a27b927",
        "8.5.12": "08bc2eba2a588654ade1357174aa646b761556c862dda0678345ee29ed481209",
        "8.6.1": "0f10e14e6ba8727db99623ec63f71db63f7057bb64553b6da5b6332673cb95dd"
    ]

    static let legacyVersion = "7.4.33"

    static func valid(_ version: String) -> Bool {
        version == legacyVersion || version.wholeMatch(of: #/8\.(?:0|[1-9][0-9]{0,3})\.(?:0|[1-9][0-9]{0,3})/#) != nil
    }

    static func requested(_ name: String) -> String? {
        guard let formula = Brew.Formula(name), formula.tap == nil, formula.family == "php",
              let version = formula.exactVersion, valid(version) else { return nil }
        return version
    }

    static func digest(_ data: Data, version: String, format: PHPSourceArchive.Format = .xz) throws -> String {
        struct Release: Decodable {
            struct Archive: Decodable { let filename: String; let sha256: String? }
            let version: String
            let source: [Archive]
        }
        guard valid(version), let release = try? JSONDecoder().decode(Release.self, from: data),
              release.version == version else { throw unavailable(version) }
        let archives = release.source.filter { $0.filename == "php-\(version).tar.\(format.rawValue)" }
        guard archives.count == 1, let sha = archives[0].sha256?.lowercased(),
              sha.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { throw unavailable(version) }
        return sha
    }

    static func unavailable(_ version: String) -> Problem {
        Problem(tr("未取得 PHP \(version) 的官方源码校验值，请检查版本及 php.net 连接后重试。",
                   "Could not verify the PHP \(version) archive. Check the version and connectivity to php.net."))
    }

    static func missingTools(_ version: String) -> Problem {
        if version == legacyVersion {
            return Problem(tr("编译 PHP 7.4.33 需要 Homebrew 的 openssl@3 和 pkgconf。", "PHP 7.4.33 requires Homebrew openssl@3 and pkgconf."))
        }
        return Problem(tr("编译 PHP \(version) 需要可用的 Homebrew OpenSSL 和 pkgconf，请检查本机依赖。",
                   "Building PHP \(version) requires Homebrew OpenSSL and pkgconf. Check the local dependencies."))
    }

    static func checksum(for version: String, network: BrewNetwork, format: PHPSourceArchive.Format = .xz) async throws -> String {
        guard valid(version) else { throw unavailable(version) }
        if format == .xz, let known = checksums[version] { return known }
        // https://www.php.net/releases/index.php?json&version=7.4.33
        if version == legacyVersion, format == .gz { return "5a2337996f07c8a097e03d46263b5c98d2c8e355227756351421003bea8f463e" }
        if version == legacyVersion, format == .bz2 { return "4e8117458fe5a475bf203128726b71bcbba61c42ad463dffadee5667a198a98a" }
        do {
            let data = try await RemoteVersions.phpRelease(version, network: network)
            return try digest(data, version: version, format: format)
        } catch {
            try Task.checkCancellation()
            throw unavailable(version)
        }
    }

    // The source hosts are separate from Homebrew's bottle servers. Keep the
    // Ruby identical across preferences so a user can switch mirrors and retry.
    private static let tuna = "mirrors.tuna.tsinghua.edu.cn"
    private static let nju = "mirrors.nju.edu.cn"
    private static let sjtu = "mirror.sjtu.edu.cn"
    private static let tencent = "mirrors.cloud.tencent.com"
    private static let zju = "mirrors.zju.edu.cn"
    private static let hit = "mirrors.hit.edu.cn"

    static func sourceURLBlock(version: String) -> String {
        let file = "php-\(version).tar.xz"
        let official = "https://www.php.net/distributions/\(file)"
        // The tested MacPorts mirrors have no 8.6.1 archive. Do not issue
        // repeated requests for a known missing file or substitute 8.6.0.
        if version == "8.6.1" {
            return """
            url "\(official)"
            mirror "https://cdn.jsdelivr.net/gh/php/web-php-distributions@7d7c7f4cedc5f03a8a1b3a09980eb2429c300233/\(file)"
            """
        }
        let series = version.split(separator: ".").prefix(2).joined()
        return mirrors(path: "macports/distfiles/php\(series)/\(file)", official: official,
                       hosts: [sjtu, tuna, tencent, nju], limit: version == "8.5.12" ? 4 : 3)
    }

    // This Gentoo distfiles path is specific to the 6.9.10 filename.
    static let onigVersion = "6.9.10"
    static let onigURLBlock = mirrors(
        path: "gentoo/distfiles/b1/onig-\(onigVersion).tar.gz",
        official: "https://sources.buildroot.net/oniguruma/onig-\(onigVersion).tar.gz",
        hosts: ["mirrors.sustech.edu.cn", "mirrors.aliyun.com", nju, hit, "mirrors.hust.edu.cn",
                "mirror.lzu.edu.cn", "mirrors.sdu.edu.cn", tencent, tuna, "mirrors.163.com", zju],
        limit: 4
    )

    // Emit only fixed HTTPS URLs. A matching preference comes first, then
    // the fastest verified hosts, with no duplicate fetches for the same URL.
    private static func mirrors(path: String, official: String, hosts: [String], limit: Int) -> String {
        func directives(preferred: String?) -> String {
            let ordered = [preferred].compactMap { $0 } + hosts.filter { $0 != preferred }
            let urls = ordered.prefix(limit).map { "https://\($0)/\(path)" }
            let sequence = preferred == nil ? [official] + urls : urls + [official]
            return sequence.enumerated().map { index, url in
                "  \(index == 0 ? "url" : "mirror") \"\(url)\""
            }.joined(separator: "\n")
        }

        // BFSU redirects to TUNA. Some bottle mirrors have no usable source
        // archive at all, so select the first verified domestic server instead.
        let unmatched = ["mirrors.ustc.edu.cn", "mirrors.cernet.edu.cn", sjtu, zju, hit]
            .filter { !hosts.contains($0) }
        var lines = [#"case ENV["HOMEBREW_BOTTLE_DOMAIN"]"#]
        for host in hosts {
            var selectors = [host]
            if host == tuna { selectors.append("mirrors.bfsu.edu.cn") }
            if host == hosts.first { selectors += unmatched }
            let cases = selectors.map { "\"https://\($0)/homebrew-bottles\"" }.joined(separator: ", ")
            lines += ["when " + cases, directives(preferred: host)]
        }
        lines += ["else", directives(preferred: nil), "end"]
        return lines.joined(separator: "\n")
    }
}
