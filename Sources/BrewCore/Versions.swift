import Foundation

public struct VersionEntry: Hashable, Sendable {
    public let formula: String
    public let version: String?
    public init(formula: String, version: String? = nil) {
        self.formula = formula
        self.version = version
    }

    public var isHistorical: Bool {
        !formula.contains("/") && formula.split(separator: "@").count == 2
            && formula.split(separator: ".").count >= 3
    }

    public func matches(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || formula.localizedCaseInsensitiveContains(text)
            || (version?.localizedCaseInsensitiveContains(text) == true)
    }

    public static func sorted(_ entries: [VersionEntry]) -> [VersionEntry] {
        entries.sorted { lhs, rhs in
            let l = lhs.version ?? lhs.formula.components(separatedBy: "@").last!
            let r = rhs.version ?? rhs.formula.components(separatedBy: "@").last!
            if l != r { return l.compare(r, options: .numeric) == .orderedDescending }
            return lhs.formula < rhs.formula
        }
    }
}

/// Search output and metadata are separate. Show names while brew resolves patch versions.
public struct VersionCatalog: Sendable {
    public var available: [VersionEntry] = []
    public var extra: [VersionEntry] = []
    public init() {}

    public func entries(for engine: Engine, installed: [String: URL], selected: String, query: String) -> [VersionEntry] {
        var items: [String: VersionEntry] = [:]
        for item in extra + available where Brew.family(item.formula) == engine.rawValue {
            items[item.formula] = item
        }
        if items[selected] == nil, Brew.family(selected) == engine.rawValue {
            items[selected] = VersionEntry(formula: selected)
        }
        for (formula, url) in installed where Brew.family(formula) == engine.rawValue {
            let version = url.lastPathComponent.components(separatedBy: "_")[0]
            items[formula] = VersionEntry(formula: formula, version: version.first?.isNumber == true ? version : nil)
        }
        let current = Set(items.values.filter { !$0.isHistorical && !$0.formula.contains("/") }.compactMap(\.version))
        let managed = installed.compactMap { name, url -> String? in
            guard Brew.family(name) == engine.rawValue, !name.contains("/"),
                  url.deletingLastPathComponent().lastPathComponent.hasPrefix("dbbrew-") else { return nil }
            return url.lastPathComponent.components(separatedBy: "_").first
        }.max { $0.compare($1, options: .numeric) == .orderedAscending }
        let results = items.values.filter { item in
            guard item.matches(query) else { return false }
            if item.formula == engine.rawValue, selected != item.formula, installed[item.formula] == nil,
               let managed, let version = item.version, managed.compare(version, options: .numeric) != .orderedAscending {
                return false
            }
            if item.isHistorical, let version = item.version, current.contains(version),
               selected != item.formula && installed[item.formula] == nil { return false }
            return true
        }
        let sorted = VersionEntry.sorted(results)
        return sorted.filter { installed[$0.formula] != nil }
            + sorted.filter { installed[$0.formula] == nil && !$0.isHistorical }
            + sorted.filter { installed[$0.formula] == nil && $0.isHistorical }
    }

    // Manual input is still available for a specific release or third-party tap.
    public static func custom(_ query: String, engine: Engine) -> String? {
        var formula = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if formula.first?.isNumber == true && !formula.contains("/") { formula = engine.rawValue + "@" + formula }
        return Brew.family(formula) == engine.rawValue ? formula : nil
    }
}

extension Brew {
    static func canonical(_ name: String) -> String {
        if name.hasPrefix("homebrew/core/") || name.hasPrefix("mongodb/brew/mongodb-community") {
            return String(name.split(separator: "/").last ?? "")
        }
        return name
    }

    static func candidates(_ text: String, for engine: Engine) -> [String] {
        let names = text.split(whereSeparator: \.isWhitespace).map { canonical(String($0)) }
        return Set(names.filter { family($0) == engine.rawValue }).sorted()
    }

    static func parseInfo(_ data: Data, for engine: Engine) throws -> [VersionEntry] {
        struct Info: Decodable {
            struct Formula: Decodable {
                struct Versions: Decodable { let stable: String? }
                let full_name: String
                let tap: String?
                let versions: Versions
                let disabled: Bool?
            }
            let formulae: [Formula]
        }
        let metadata = try JSONDecoder().decode(Info.self, from: data)
        return metadata.formulae.compactMap { item in
            var name = canonical(item.full_name)
            if let tap = item.tap, !name.contains("/") { name = canonical(tap + "/" + name) }
            guard family(name) == engine.rawValue, item.disabled != true,
                  let version = item.versions.stable, !version.isEmpty else { return nil }
            return VersionEntry(formula: name, version: version)
        }
    }

    public func search(_ engine: Engine) async throws -> [VersionEntry] {
        let regex = "/(^|/)\(engine.rawValue)(@[0-9]+([.][0-9]+){0,2})?$/"
        let data = try await readMetadata(["search", "--formula", regex])
        let names = Self.candidates(String(decoding: data, as: UTF8.self), for: engine)
        return names.map { VersionEntry(formula: $0) }
    }

    public func details(_ candidates: [VersionEntry], for engine: Engine) async throws -> [VersionEntry] {
        let names = candidates.map(\.formula).filter { Self.family($0) == engine.rawValue }.map { name in
            engine == .mongodb && !name.contains("/") ? "mongodb/brew/" + name : name
        }
        guard !names.isEmpty else { return [] }
        let data = try await readMetadata(["info", "--json=v2", "--formula"] + names)
        return try Self.parseInfo(data, for: engine)
    }

    // Keep the full JSON off the main actor. A file avoids blocking brew on a full pipe.
    func readMetadata(_ arguments: [String], dependencyCheck: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let fm = FileManager.default
        let temporary = fm.temporaryDirectory
        let output = temporary.appendingPathComponent("dbbrew-search-" + UUID().uuidString)
        try Data().write(to: output, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.currentDirectoryURL = fm.homeDirectoryForCurrentUser
        var env = processEnvironment(forBrew: true)
        // The launch check uses cached metadata. Only interactive searches request a refresh.
        env["HOMEBREW_NO_ANALYTICS"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        env["HOMEBREW_FORCE_API_AUTO_UPDATE"] = dependencyCheck ? nil : "1"
        process.environment = env
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while process.isRunning {
            guard ContinuousClock.now < end else { throw Problem(tr("Homebrew 查询超时", "The Homebrew query timed out.")) }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw Problem(tr("Homebrew 查询失败", "The Homebrew query failed.")) }
        return try Data(contentsOf: output)
    }
}
