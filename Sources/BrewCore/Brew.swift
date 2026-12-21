import Foundation

/// Discovery is local and read-only. Only an explicit install produces brew commands.
public struct Brew: Sendable {
    public let executable: URL
    public let prefix: URL
    public let network: BrewNetwork

    public static let formulas = Engine.allCases.map(\.rawValue) + ["mkcert"]

    static var mongoNeedsLLVM: Bool {
        #if arch(x86_64)
        if #unavailable(macOS 15) { return true }
        #endif
        return false
    }

    private static let mongoCompatibilityRack = "dbbrew-llvm-mongodb-community@9.0.9"

    // Each group requires one executable. Older MariaDB versions use MySQL names.
    private static let requirements: [String: [[String]]] = [
        "mysql": [["bin/mysqld"]],
        "mariadb": [["bin/mariadbd", "bin/mysqld"],
                    ["bin/mariadb-install-db", "bin/mysql_install_db", "scripts/mariadb-install-db"]],
        "postgresql": [["bin/postgres"], ["bin/initdb"]],
        "redis": [["bin/redis-server"]],
        "memcached": [["bin/memcached"]],
        "mongodb-community": [["bin/mongod"]],
        "nginx": [["bin/nginx"]],
        "php": [["sbin/php-fpm"]],
        "mkcert": [["bin/mkcert"]]
    ]

    /// Only accept supported engines, optionally qualified by owner/tap and a numeric version.
    struct Formula {
        let name: String
        let family: String
        let tap: String?
        let exactVersion: String?

        func accepts(_ version: String) -> Bool {
            if family == "nginx", version.compare("1.19.5", options: .numeric) == .orderedAscending {
                return false
            }
            guard let pin = name.split(separator: "@").dropFirst().first.map(String.init) else { return true }
            return version == pin || (exactVersion == nil && version.hasPrefix(pin + "."))
        }

        // A patch release can be provided by a dedicated formula, a maintained
        // series (php@8.5, redis@7), or the default formula.
        var optNames: [String] {
            guard tap == nil, let exactVersion else { return [name] }
            let parts = exactVersion.split(separator: ".")
            return [name, "\(family)@\(parts[0]).\(parts[1])", "\(family)@\(parts[0])", family]
        }

        init?(_ input: String) {
            guard !input.isEmpty, input.utf8.count <= 180 else { return nil }
            let parts = input.components(separatedBy: "/")
            guard parts.count == 1 || parts.count == 3, let name = parts.last else { return nil }
            for part in parts.dropLast() {
                guard !part.contains(".."),
                      part.range(of: #"\A[a-z0-9][a-z0-9._-]*\z"#, options: .regularExpression) != nil
                else { return nil }
            }
            let fields = name.components(separatedBy: "@")
            guard fields.count <= 2, let family = fields.first, Brew.requirements[family] != nil,
                  family != "mkcert" || input == "mkcert" else { return nil }
            if fields.count == 2 {
                let numbers = fields[1].components(separatedBy: ".")
                guard numbers.count <= (family == "mysql" ? 4 : 3), numbers.allSatisfy({ part in
                    !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
                }) else { return nil }
                if family == "php", numbers.count == 3, numbers.first == "8", !PHPRelease.valid(fields[1]) { return nil }
                self.exactVersion = numbers.count >= 3 ? fields[1] : nil
            } else {
                self.exactVersion = nil
            }
            self.family = family
            self.name = name
            self.tap = parts.count == 3 ? parts.dropLast().joined(separator: "/") : nil
        }
    }

    public static func family(_ formula: String) -> String? { Formula(formula)?.family }

    public init(executable: URL, network: BrewNetwork = BrewNetwork()) {
        // Preserve /usr/local/bin/brew even when it points into /usr/local/Homebrew.
        self.executable = executable
        self.prefix = executable.deletingLastPathComponent().deletingLastPathComponent()
        self.network = network
    }

    public func configured(network: BrewNetwork) -> Brew {
        Brew(executable: executable, network: network)
    }

    public static func detect() -> Brew? {
        #if arch(arm64)
        let defaults = ["/opt/homebrew", "/usr/local"]
        #else
        let defaults = ["/usr/local", "/opt/homebrew"]
        #endif
        return detect(environment: ProcessInfo.processInfo.environment, standardPrefixes: defaults)
    }

    static func detect(environment: [String: String], standardPrefixes: [String]) -> Brew? {
        var prefixes = standardPrefixes
        if let preferred = environment["HOMEBREW_PREFIX"], preferred.hasPrefix("/") {
            prefixes.insert(preferred, at: 0)
        }
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in prefixes.map({ $0 + "/bin" }) + path where directory.hasPrefix("/") {
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("brew")
            guard !isLegacy(url), !isLegacy(url.resolvingSymlinksInPath()), isExecutable(url) else { continue }
            return Brew(executable: url)
        }
        return nil
    }

    private static func isLegacy(_ url: URL) -> Bool {
        url.pathComponents.contains { $0.lowercased() == ".db-brew-server" }
    }

    private static func isExecutable(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
            && (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private struct Keg {
        let formula: Formula
        let directory: URL
        let version: String?
        let tap: String?
        let linked: Bool

        var official: String { formula.family == "mongodb-community" ? "mongodb/brew" : "homebrew/core" }
        var qualifier: String {
            guard let tap, tap != official else { return "" }
            if tap == "dbbrew/local" && directory.deletingLastPathComponent().lastPathComponent.hasPrefix("dbbrew-") {
                return ""
            }
            // brew version-install extracts exact historical releases to a personal versions tap.
            if formula.exactVersion != nil && tap.hasSuffix("/versions") { return "" }
            return tap + "/"
        }

        func matches(_ request: Formula) -> Bool {
            if let expected = request.tap {
                guard expected.replacingOccurrences(of: "/homebrew-", with: "/") == tap else { return false }
            } else if !qualifier.isEmpty { return false }
            guard let version else { return request.name == formula.name }
            return request.accepts(version)
        }

        static func newer(_ lhs: Keg, _ rhs: Keg) -> Bool {
            let l = lhs.version == nil ? "" : lhs.directory.lastPathComponent
            let r = rhs.version == nil ? "" : rhs.directory.lastPathComponent
            if l != r { return l.compare(r, options: .numeric) == .orderedDescending }
            if lhs.linked != rhs.linked { return lhs.linked }
            return lhs.formula.name < rhs.formula.name
        }
    }

    private func inspect(_ formula: Formula, at directory: URL, linked: Bool, direct: Bool = false) -> Keg? {
        let version: String?
        if direct {
            // A real directory under opt has no verified patch number.
            guard formula.exactVersion == nil else { return nil }
            version = nil
        } else {
            guard let match = directory.lastPathComponent.wholeMatch(of: #/([0-9]+(?:\.[0-9]+){0,3})(?:_[0-9]+)?/#),
                  formula.family == "mysql" || match.1.filter({ $0 == "." }).count <= 2,
                  formula.accepts(String(match.1)) else { return nil }
            version = String(match.1)
        }
        guard let groups = Self.requirements[formula.family] else { return nil }
        for alternatives in groups {
            guard alternatives.contains(where: { relative in
                let tool = directory.appendingPathComponent(relative).resolvingSymlinksInPath()
                return tool.path.hasPrefix(directory.path + "/") && Self.isExecutable(tool)
            }) else { return nil }
        }
        var tap: String?
        let receipt = directory.appendingPathComponent("INSTALL_RECEIPT.json")
        if FileManager.default.fileExists(atPath: receipt.path) {
            guard receipt.resolvingSymlinksInPath().path == receipt.path,
                  let data = try? Data(contentsOf: receipt),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let source = json["source"] as? [String: Any], let origin = source["tap"] as? String
            else { return nil }
            let name = origin.lowercased().replacingOccurrences(of: "/homebrew-", with: "/")
            guard name == "homebrew/core" || Formula(name + "/" + formula.name)?.tap == name else { return nil }
            tap = name
        }
        let rackName = directory.deletingLastPathComponent().lastPathComponent
        if rackName == Self.mongoCompatibilityRack {
            guard tap == "dbbrew/local", version == "9.0.9", formula.family == "mongodb-community" else { return nil }
        } else if rackName.hasPrefix("dbbrew-") {
            guard let version, rackName == "dbbrew-\(formula.family)@" + version, tap == "dbbrew/local" else { return nil }
            if Self.mongoNeedsLLVM && rackName == "dbbrew-mongodb-community@9.0.9" { return nil }
        }
        return Keg(formula: formula, directory: directory, version: version, tap: tap, linked: linked)
    }

    /// Enumerate only the supported racks. No brew link, upgrade or process launch is involved.
    private func localKegs(for family: String? = nil) -> [Keg] {
        let base = prefix.resolvingSymlinksInPath()
        guard !Self.isLegacy(base) else { return [] }
        let cellar = base.appendingPathComponent("Cellar", isDirectory: true)
        let opt = base.appendingPathComponent("opt", isDirectory: true)
        func entries(_ folder: URL) -> [String] {
            guard folder.resolvingSymlinksInPath().path == folder.path else { return [] }
            return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        }
        func rack(_ name: String) -> Formula? {
            if name == Self.mongoCompatibilityRack, family == nil || family == "mongodb-community" {
                return Formula("mongodb-community@9.0.9")
            }
            if name.hasPrefix("dbbrew-") {
                guard let ref = Formula(String(name.dropFirst("dbbrew-".count))),
                      ref.name.contains("@"), family == nil || family == ref.family
                else { return nil }
                return ref
            }
            if let family, name != family && !name.hasPrefix(family + "@") { return nil }
            return Formula(name)
        }
        var kegs: [Keg] = []
        var linked = Set<String>()
        for name in entries(opt) {
            guard let formula = rack(name) else { continue }
            let entry = opt.appendingPathComponent(name, isDirectory: true)
            let target = entry.resolvingSymlinksInPath()
            let direct = target.path == entry.path
            if !direct {
                let parent = target.deletingLastPathComponent()
                guard parent.deletingLastPathComponent().path == cellar.path,
                      let source = rack(parent.lastPathComponent), source.family == formula.family,
                      source.accepts(String(target.lastPathComponent.prefix { $0 != "_" })) else { continue }
            }
            if let keg = inspect(formula, at: target, linked: true, direct: direct) {
                kegs.append(keg)
                linked.insert(target.path)
            }
        }
        for name in entries(cellar) {
            guard let formula = rack(name) else { continue }
            let folder = cellar.appendingPathComponent(name, isDirectory: true)
            for release in entries(folder) {
                let path = folder.appendingPathComponent(release, isDirectory: true)
                guard !linked.contains(path.path), path.resolvingSymlinksInPath().path == path.path,
                      let keg = inspect(formula, at: path, linked: false) else { continue }
                kegs.append(keg)
            }
        }
        return kegs
    }

    public func localFormulas() -> [String] {
        var names = Set<String>()
        for (name, kegs) in Dictionary(grouping: localKegs(), by: { $0.qualifier + $0.formula.name }) {
            names.insert(name)
            guard let current = kegs.first(where: \.linked) ?? kegs.sorted(by: Keg.newer).first,
                  current.formula.family != "mkcert" else { continue }
            for keg in kegs {
                if let version = keg.version, version != current.version {
                    names.insert(keg.qualifier + keg.formula.family + "@" + version)
                }
            }
        }
        return names.sorted()
    }

    public func installed(_ formula: String) -> URL? {
        guard let request = Formula(formula) else { return nil }
        let kegs = localKegs(for: request.family).filter { $0.matches(request) }
        let preferred = kegs.first { $0.linked && $0.formula.name == request.name }
        return (preferred ?? kegs.sorted(by: Keg.newer).first)?.directory
    }

    /// Resolve the requested patch against current Homebrew metadata immediately before installation.
    public func installationPlan(_ formula: String) async throws -> [Command] {
        let fallback = try install(formula)
        guard !fallback.isEmpty, let ref = Formula(formula), ref.tap == nil,
              let version = ref.exactVersion, let engine = Engine(rawValue: ref.family),
              engine != .mongodb else { return fallback }
        let names = ref.optNames
        do {
            let candidates = try await search(engine).filter { names.contains($0.formula) }
            let current = try await details(candidates, for: engine)
            try Task.checkCancellation()
            // Never replace an existing keg in a different patch line, including an older
            // installation that brew would otherwise upgrade during an ordinary install.
            if installed(formula) != nil { return [] }
            for name in names where current.contains(VersionEntry(formula: name, version: version)) {
                guard !FileManager.default.fileExists(atPath: prefix.appendingPathComponent("opt/\(name)").path)
                else { continue }
                return [Command(executable, ["install", "--formula", name])]
            }
        } catch {
            try Task.checkCancellation()
        }
        return fallback
    }

    public func install(_ formula: String) throws -> [Command] {
        guard let ref = Formula(formula) else { throw Problem(tr("不支持此 Homebrew 软件包。", "This Homebrew formula is not supported.")) }
        guard installed(formula) == nil else { return [] }
        if ref.tap == nil && ref.family == "mongodb-community" {
            return [
                Command(executable, ["tap", "mongodb/brew"]),
                Command(executable, ["install", "--formula", "mongodb/brew/\(ref.name)"])
            ]
        }
        if ref.tap == nil && ref.exactVersion != nil {
            return [Command(executable, ["version-install", ref.name])]
        }
        return [Command(executable, ["install", "--formula", formula])]
    }
}
