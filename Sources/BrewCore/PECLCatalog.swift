import Foundation
import CryptoKit

public struct PECLRelease: Identifiable, Hashable, Sendable {
    public let package: String
    public let version: String
    public let stability: String
    public let minimumPHP: String?
    public var id: String { package + "-" + version }

    public init(package: String, version: String, stability: String, minimumPHP: String? = nil) {
        self.package = package
        self.version = version
        self.stability = stability
        self.minimumPHP = minimumPHP
    }
}

public struct PECLRequirement: Equatable, Sendable {
    public let name: String
    public let package: String?
    public let minimum: String?
    public let maximum: String?
    public let excluded: [String]
    public let conflicting: Bool

    public init(name: String, package: String? = nil, minimum: String? = nil, maximum: String? = nil,
                excluded: [String] = [], conflicting: Bool = false) {
        self.name = name
        self.package = package
        self.minimum = minimum
        self.maximum = maximum
        self.excluded = excluded
        self.conflicting = conflicting
    }

    /// For a conflict, only versions outside the declared range may be loaded.
    public func allows(_ version: String) -> Bool {
        PHPBounds(min: minimum, max: maximum, excluded: excluded).allows(version) != conflicting
    }
}

/// Query PECL itself. No local PEAR installation, global channels or shell config.
public struct PECLCatalog: Sendable {
    private let fetch: @Sendable (String, Int) async throws -> Data
    private static let xmlLimit = 12 * 1024 * 1024
    private static let sourceLimit = 128 * 1024 * 1024

    public init(network: BrewNetwork) {
        fetch = { path, limit in try await Self.request(path, limit: limit, network: network) }
    }

    init(fetch: @escaping @Sendable (String, Int) async throws -> Data) {
        self.fetch = fetch
    }

    private static var invalid: Problem {
        Problem(tr("PECL 元数据不完整或与所选版本不符，请刷新后重试。",
                   "Incomplete or mismatched PECL metadata. Refresh and try again."))
    }

    private static func packageName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}/#) != nil
    }

    private static func versionName(_ name: String) -> Bool {
        name.wholeMatch(of: #/[0-9][a-zA-Z0-9._+-]{0,95}/#) != nil && !name.contains("..")
    }

    public func packages() async throws -> [String] {
        let list = try await xml("rest/p/packages.xml", root: "a")
        guard list.text("c") == "pecl.php.net" else { throw Self.invalid }
        var seen = Set<String>()
        let packages = list.nodes("p").compactMap { item -> String? in
            guard let name = item.value, Self.packageName(name), seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
        guard !packages.isEmpty else { throw Self.invalid }
        return packages.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func releases(for package: String, phpVersion: String) async throws -> [PECLRelease] {
        guard Self.packageName(package), Self.versionName(phpVersion) else { throw Self.invalid }
        let key = package.lowercased()
        // PECL publishes REST 1.1. A category contains per-version PHP bounds,
        // avoiding a separate request for each of hundreds of historical versions.
        do {
            let info = try await xml("rest/p/\(key)/info.xml", root: "p")
            guard info.text("n")?.lowercased() == key, info.text("c") == "pecl.php.net",
                  let category = info.text("ca"), category.wholeMatch(of: #/[a-zA-Z0-9 _-]{1,128}/#) != nil
            else { throw Self.invalid }
            let segment = category.replacingOccurrences(of: " ", with: "%2B")
            let list = try await xml("rest/c/\(segment)/packagesinfo.xml", root: "f")
            guard let entry = list.nodes("pi").first(where: { $0.child("p")?.text("n")?.lowercased() == key }),
                  entry.child("p")?.text("c") == "pecl.php.net" else { throw Self.invalid }
            guard let versions = entry.child("a") else { return [] }
            var constraints: [String: PHPBounds] = [:]
            for dependency in entry.nodes("deps") {
                guard let version = dependency.text("v"), let data = dependency.text("d") else { continue }
                constraints[version] = PHPBounds(index: data)
            }
            return Self.releases(package, versions, constraints, phpVersion)
        } catch {
            try Task.checkCancellation()
            // Some old categories have incomplete indexes. Keep the official
            // release list available and validate individual selections below.
            let list = try await xml("rest/r/\(key)/allreleases.xml", root: "a")
            guard list.text("p")?.lowercased() == key, list.text("c") == "pecl.php.net" else { throw Self.invalid }
            return Self.releases(package, list, [:], phpVersion)
        }
    }

    private static func releases(_ package: String, _ list: XMLElement, _ bounds: [String: PHPBounds],
                                 _ php: String) -> [PECLRelease] {
        var seen = Set<String>()
        return list.nodes("r").compactMap { item in
            guard let version = item.text("v"), versionName(version), let state = item.text("s"),
                  seen.insert(version).inserted, bounds[version]?.allows(php) != false else { return nil }
            return PECLRelease(package: package, version: version, stability: state, minimumPHP: bounds[version]?.min)
        }
    }

    /// The package manifest is authoritative. Never infer compatibility from a
    /// release number, a UI selection, or the less detailed category index.
    public func validate(_ release: PECLRelease, phpVersion: String) async throws {
        _ = try await requirements(release, phpVersion: phpVersion)
    }

    public func requirements(_ release: PECLRelease, phpVersion: String) async throws -> [PECLRequirement] {
        guard Self.packageName(release.package), Self.versionName(release.version),
              Self.versionName(phpVersion) else { throw Self.invalid }
        let key = release.package.lowercased()
        let manifest = try await xml("rest/r/\(key)/package.\(release.version).xml", root: "package")
        guard manifest.text("name")?.lowercased() == key else { throw Self.invalid }
        let required: PHPBounds
        let dependencies: [PECLRequirement]
        if let version = manifest.child("version")?.text("release") {
            guard version == release.version, manifest.text("channel") == "pecl.php.net",
                  let group = manifest.child("dependencies")?.child("required"), let php = group.child("php"),
                  let minimum = php.text("min"), Self.versionName(minimum) else { throw Self.invalid }
            required = try Self.bounds(php)
            dependencies = try (group.nodes("extension") + group.nodes("package")).compactMap { item in
                let package = item.name == "package"
                if package && item.text("channel")?.lowercased() != "pecl.php.net" { return nil }
                guard let name = item.text("name"), Self.dependencyName(name, package: package) else { throw Self.invalid }
                let bounds = try Self.bounds(item)
                return PECLRequirement(name: name, package: package ? name : nil, minimum: bounds.min,
                                       maximum: bounds.max, excluded: bounds.excluded, conflicting: item.child("conflicts") != nil)
            }
        } else {
            guard let old = manifest.child("release"), old.text("version") == release.version else { throw Self.invalid }
            let items = (old.child("deps")?.nodes("dep") ?? []).filter {
                !["yes", "true", "1"].contains($0.attribute(forName: "optional")?.stringValue?.lowercased() ?? "")
            }
            required = PHPBounds(legacy: items)
            dependencies = try items.compactMap { item in
                guard let type = item.attribute(forName: "type")?.stringValue, ["pkg", "ext"].contains(type) else { return nil }
                let package = type == "pkg"
                if package && item.attribute(forName: "channel")?.stringValue != "pecl.php.net" { return nil }
                guard let name = item.value, Self.dependencyName(name, package: package) else { throw Self.invalid }
                let relation = item.attribute(forName: "rel")?.stringValue ?? "has"
                var bounds = PHPBounds()
                if let version = item.attribute(forName: "version")?.stringValue {
                    guard Self.versionName(version) else { throw Self.invalid }
                    bounds.apply(relation, version: version)
                }
                return PECLRequirement(name: name, package: package ? name : nil, minimum: bounds.min,
                                       maximum: bounds.max, excluded: bounds.excluded, conflicting: relation == "not")
            }
        }
        guard required.allows(phpVersion) else {
            throw Problem(tr("\(release.id) 不支持 PHP \(phpVersion)，请选择其他版本。",
                             "\(release.id) does not support PHP \(phpVersion). Choose another release."))
        }
        return dependencies
    }

    private static func dependencyName(_ name: String, package: Bool) -> Bool {
        package ? packageName(name) : name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9 _.-]{0,127}/#) != nil
    }

    private static func bounds(_ item: XMLElement) throws -> PHPBounds {
        let excluded = item.nodes("exclude").compactMap(\.value)
        let min = item.text("min"), max = item.text("max")
        guard ([min, max].compactMap { $0 } + excluded).allSatisfy(versionName) else { throw invalid }
        return PHPBounds(min: min, max: max, excluded: excluded)
    }

    public func download(_ release: PECLRelease, phpVersion: String, to file: URL) async throws {
        try await validate(release, phpVersion: phpVersion)
        let key = release.package.lowercased()
        let metadata = try await xml("rest/r/\(key)/\(release.version).xml", root: "r")
        guard let name = metadata.text("p"), name.lowercased() == key, Self.packageName(name),
              metadata.text("c") == "pecl.php.net", metadata.text("v") == release.version,
              let count = metadata.text("f").flatMap(Int.init), (1...Self.sourceLimit).contains(count) else { throw Self.invalid }
        // Preserve the published case (e.g. APCu is distributed as apcu).
        // Never follow the <g> URL, a mirror or a redirect supplied in metadata.
        let bytes = try await fetch("get/\(name)-\(release.version).tgz", count)
        try Task.checkCancellation()
        guard bytes.count == count, bytes.starts(with: [0x1f, 0x8b, 8]),
              Self.checksum(bytes, metadata: metadata) else {
            throw Problem(tr("PECL 下载包校验失败，已停止安装。", "PECL archive verification failed. Installation stopped."))
        }
        try bytes.write(to: file, options: .withoutOverwriting)
    }

    private static func checksum(_ data: Data, metadata: XMLElement) -> Bool {
        // PECL usually only supplies <f> (bytes). Check published digests when
        // present, in addition to TLS and per-file checks before compilation.
        if let sha = metadata.text("sha256"),
           SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() != sha.lowercased() { return false }
        if let md5 = metadata.text("md5") ?? metadata.text("md5sum"),
           Insecure.MD5.hash(data: data).map({ String(format: "%02x", $0) }).joined() != md5.lowercased() { return false }
        return true
    }

    private func xml(_ path: String, root: String) async throws -> XMLElement {
        var data = try await fetch(path, Self.xmlLimit)
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= Self.xmlLimit, !data.contains(0),
              data.range(of: Data("<!ENTITY".utf8)) == nil else { throw Self.invalid }
        // Some PECL categories concatenate XML documents, retaining a second
        // <?xml …?> inside <pi>. These declarations are not valid XML nodes.
        if root == "f" {
            let text = String(decoding: data, as: UTF8.self)
            data = Data(text.replacing(#/<\?xml[^>]*\?>/#, with: "").utf8)
        }
        guard let document = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
              let element = document.rootElement(), element.name == root else { throw Self.invalid }
        return element
    }

    // Match DB Brew's explicit proxy setting, including SOCKS5 hostname resolution.
    private static func request(_ path: String, limit: Int, network: BrewNetwork) async throws -> Data {
        try Task.checkCancellation()
        let archive = path.hasPrefix("get/")
        let proxy = network.proxy ?? ""
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        let arguments = ["-q", "--silent", "--fail", "--proto", "=https", "--proxy", proxy,
                          "--noproxy", proxy.isEmpty ? "*" : "", "--connect-timeout", "10",
                          "--max-time", archive ? "180" : "30", "--max-filesize", String(limit),
                          "--user-agent", "DB-Brew-Server", "--write-out", "%{http_code}"]
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("dbbrew-pecl-" + UUID().uuidString)
        try Data().write(to: output, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: output) }
        curl.arguments = arguments + ["--output", output.path, "https://pecl.php.net/" + path]
        curl.environment = ["PATH": "/usr/bin:/bin"]
        curl.standardInput = FileHandle.nullDevice
        curl.standardError = FileHandle.nullDevice
        let status = Pipe()
        curl.standardOutput = status
        try curl.run()
        defer { if curl.isRunning { curl.terminate() } }
        while curl.isRunning {
            try await Task.sleep(nanoseconds: 75_000_000)
            if let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
                throw Self.invalid
            }
        }
        try Task.checkCancellation()
        guard curl.terminationStatus == 0, status.fileHandleForReading.readDataToEndOfFile() == Data("200".utf8) else {
            throw Problem(tr("无法从 pecl.php.net 获取 \(path)，请检查网络和代理设置后重试。",
                             "Could not fetch \(path) from pecl.php.net. Check the network and proxy, then retry."))
        }
        let data = try Data(contentsOf: output, options: .mappedIfSafe)
        guard data.count <= limit else { throw Self.invalid }
        return data
    }
}

private extension XMLElement {
    var value: String? { stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
    // packagesinfo.xml sometimes embeds <a> under the allreleases namespace.
    func nodes(_ name: String) -> [XMLElement] {
        (children ?? []).compactMap { $0.localName == name ? $0 as? XMLElement : nil }
    }
    func child(_ name: String) -> XMLElement? { nodes(name).first }
    func text(_ name: String) -> String? { child(name)?.value }
}

private struct PHPBounds {
    var min: String?
    var max: String?
    var excluded: [String] = []

    init(min: String? = nil, max: String? = nil, excluded: [String] = []) {
        self.min = min
        self.max = max
        self.excluded = excluded
    }

    // Only read the PHP constraint fields in PECL's serialized dependency index.
    // Never deserialize server-controlled objects or evaluate PHP.
    init(index: String) {
        self.init()
        if let php = index.firstMatch(of: #/s:3:"php";a:[0-9]+:\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/#) {
            let data = String(php.1)
            for match in data.matches(of: #/s:[0-9]+:"(min|max|exclude)";s:[0-9]+:"([^"]+)";/#) {
                let version = String(match.2)
                switch match.1 {
                case "min": min = version
                case "max": max = version
                default: excluded.append(version)
                }
            }
            if let list = data.firstMatch(of: #/s:7:"exclude";a:[0-9]+:\{([^{}]*)\}/#) {
                excluded += list.1.matches(of: #/s:[0-9]+:"([^"]+)";/#).map { String($0.1) }
            }
        } else if let dep = index.firstMatch(of: #/s:4:"type";s:3:"php";[^{}]*?s:3:"rel";s:[0-9]+:"([a-z]+)";[^{}]*?s:7:"version";s:[0-9]+:"([^"]+)";/#) {
            apply(String(dep.1), version: String(dep.2))
        }
    }

    init(legacy: [XMLElement]) {
        self.init()
        for item in legacy where item.attribute(forName: "type")?.stringValue == "php" {
            if let relation = item.attribute(forName: "rel")?.stringValue,
               let version = item.attribute(forName: "version")?.stringValue {
                apply(relation, version: version)
            }
        }
    }

    mutating func apply(_ relation: String, version: String) {
        switch relation {
        case "ge", "gt": min = version
        case "le", "lt": max = version
        case "eq": min = version; max = version
        default: break
        }
        if ["gt", "lt", "ne"].contains(relation) { excluded.append(version) }
    }

    func allows(_ version: String) -> Bool {
        let parts = Self.components(version)
        if let min, Self.compare(parts, Self.components(min)) < 0 { return false }
        if let max, Self.compare(parts, Self.components(max)) > 0 { return false }
        return !excluded.contains { Self.compare(parts, Self.components($0)) == 0 }
    }

    // PHP version_compare orders dev < alpha < beta < RC < release < patch.
    // Extension constraints and actual releases can both have these suffixes.
    private static func components(_ version: String) -> [String] {
        version.matches(of: #/[a-zA-Z]+|[0-9]+/#).map { $0.0.lowercased() }
    }

    private static func compare(_ left: [String], _ right: [String]) -> Int {
        func rank(_ token: String) -> Int {
            switch token {
            case "dev": return 0
            case "alpha", "a": return 1
            case "beta", "b": return 2
            case "rc": return 3
            case "pl", "p": return 5
            default: return token.first?.isNumber == true ? 4 : -1
            }
        }
        for (a, b) in zip(left, right) {
            let lhs = rank(a), rhs = rank(b)
            if lhs != rhs { return lhs - rhs }
            if lhs == 4 {
                let result = a.compare(b, options: .numeric)
                if result != .orderedSame { return result.rawValue }
            }
        }
        if left.count == right.count { return 0 }
        if left.count < right.count { return rank(right[left.count]) < 4 ? 1 : -1 }
        return rank(left[right.count]) < 4 ? -1 : 1
    }
}
