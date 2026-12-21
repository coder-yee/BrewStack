import Foundation

/// The display names are never used as arguments. Only short names resolved from
/// the saved service configurations can become --only-dependencies targets.
public struct DependencyReport: Equatable, Sendable {
    public let installs: [String]
    public let upgrades: [String]
    public let affected: [String]
    public let issues: [String]
    public let proxyIssue: String?
    public let reused: [String]
    fileprivate let targets: [String]
    fileprivate let needsCertificateTool: Bool
    fileprivate var recipes: [LocalRecipe] = []
    public var usesLocalRecipe: Bool { !recipes.isEmpty }

    public var needsInstall: Bool { !installs.isEmpty && upgrades.isEmpty }
    public var count: Int { installs.count + upgrades.count }

    public init(installs: [String] = [], upgrades: [String] = [], affected: [String] = [],
                issues: [String] = [], proxyIssue: String? = nil, reused: [String] = []) {
        self.init(installs: installs, upgrades: upgrades, affected: affected, issues: issues,
                  proxyIssue: proxyIssue, targets: [], needsCertificateTool: false, reused: reused)
    }

    fileprivate init(installs: [String], upgrades: [String], affected: [String], issues: [String],
                     proxyIssue: String?, targets: [String], needsCertificateTool: Bool, reused: [String]) {
        self.installs = installs
        self.upgrades = upgrades
        self.affected = affected
        self.issues = issues
        self.proxyIssue = proxyIssue
        self.targets = targets
        self.needsCertificateTool = needsCertificateTool
        self.reused = reused
    }
}

extension Brew {
    /// Never pass a fully qualified name to install, even with --dry-run:
    /// some Brew versions tap or trust the repository before processing that flag.
    func dependencyTarget(_ saved: String) async throws -> String {
        guard let ref = Formula(saved), let engine = Engine(rawValue: ref.family) else {
            throw Problem(tr("不支持此公式", "Unsupported formula"))
        }
        let candidates: [String]
        if ref.exactVersion != nil && ref.tap == nil && engine != .mongodb {
            let pattern = "/(^|/)\(ref.family)(@[0-9]+([.][0-9]+){0,2})?$/"
            let result = try await readMetadata(["search", "--formula", pattern], dependencyCheck: true)
            let names = Self.candidates(String(decoding: result, as: UTF8.self), for: engine)
            let installedName = installed(saved)?.deletingLastPathComponent().lastPathComponent
            candidates = ref.optNames.filter { names.contains($0) || $0 == installedName }
        } else {
            candidates = [ref.name]
        }
        if !candidates.isEmpty {
            let data = try await readMetadata(["info", "--json=v2", "--formula"] + candidates, dependencyCheck: true)
            let entries = try Self.parseInfo(data, for: engine)
            for name in candidates {
                let full = ref.tap.map { $0 + "/" + name } ?? name
                if entries.contains(where: {
                    $0.formula == Self.canonical(full) && (ref.exactVersion == nil || $0.version == ref.exactVersion)
                }) { return name }
            }
            // Core may resolve a bare alias such as postgresql to postgresql@18.
            if ref.name == ref.family, ref.tap == nil, entries.count == 1,
               let alias = entries.first?.formula, alias.hasPrefix(ref.family + "@") {
                return alias
            }
        }
        if ref.exactVersion != nil {
            throw Problem(tr("本机尚无匹配此版本的公式", "No matching formula for this version"))
        }
        throw Problem(tr("未找到匹配的可信公式", "No matching trusted formula"))
    }

    func changes(for target: String) async throws -> DependencyChanges {
        let data = try await readMetadata(["install", "--formula", "--only-dependencies", "--dry-run", target],
                                          dependencyCheck: true)
        return try DependencyChanges.parse(String(decoding: data, as: UTF8.self), for: target)
    }

    public func dependencyReport(for workspace: Workspace) async throws -> DependencyReport {
        let services = workspace.requiredFormulas.sorted()
        guard !services.isEmpty else { return DependencyReport() }
        async let proxyIssue = network.proxyIssue()
        var installs = Set<String>(), upgrades = Set<String>(), affected = Set<String>()
        var targets = Set<String>(), issues = [String]()
        var reused = Set<String>(), recipes = [LocalRecipe]()
        var cache = [String: DependencyChanges]()
        for name in services {
            try Task.checkCancellation()
            do {
                // Inspect the selected installation, never the latest release's build
                // requirements, when a usable service already exists in the Cellar.
                if let keg = installed(name) {
                    let missing = missingRuntimeDependencies(in: keg)
                    if missing.isEmpty { continue }
                    issues.append(name + " · " + tr("缺少运行库 ", "Missing runtime libraries ") + missing.joined(separator: ", "))
                }
                // A release check is deferred to the user's install action.
                if let version = PHPRelease.requested(name) {
                    if canBuildPHP(version) { continue }
                    if version == PHPRelease.legacyVersion { throw PHPRelease.missingTools(version) }
                }
                if name == "mongodb-community", try binaryRecipe(for: name, info: Data()) != nil { continue }
                let target = try await dependencyTarget(name)
                if cache[target] == nil { cache[target] = try await changes(for: target) }
                guard let result = cache[target], !result.installs.isEmpty || !result.upgrades.isEmpty else { continue }
                if !result.upgrades.isEmpty, let build = try await cacheBuild(for: target, changes: result) {
                    reused.formUnion(build.reused)
                    if let event = build.event {
                        installs.insert(event.package)
                        if !recipes.contains(event) { recipes.append(event) }
                        affected.insert(name)
                    }
                    continue
                }
                if !result.upgrades.isEmpty, try await compatibleRecipe(for: target, request: name) != nil {
                    // This variant needs no separate, global dependency installation.
                    continue
                }
                installs.formUnion(result.installs)
                upgrades.formUnion(result.upgrades)
                affected.insert(name)
                targets.insert(target)
            } catch {
                try Task.checkCancellation()
                issues.append(name + " · " + error.localizedDescription)
            }
        }

        // mkcert itself is a support tool for HTTPS. Installing it never trusts a root.
        let https = workspace.instances.filter { $0.engine == .nginx && $0.sites.contains { $0.isEnabled && $0.https } }
        var certificateTool = false
        if !https.isEmpty && installed("mkcert") == nil {
            do {
                let result = try await changes(for: "mkcert")
                installs.insert("mkcert")
                installs.formUnion(result.installs)
                upgrades.formUnion(result.upgrades)
                affected.formUnion(https.map(\.formula))
                certificateTool = true
            } catch {
                try Task.checkCancellation()
                issues.append("mkcert · " + error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        var report = await DependencyReport(installs: installs.subtracting(upgrades).sorted(), upgrades: upgrades.sorted(),
                                      affected: affected.sorted(), issues: issues, proxyIssue: proxyIssue,
                                      targets: targets.sorted(), needsCertificateTool: certificateTool, reused: reused.sorted())
        report.recipes = recipes
        return report
    }

    /// Re-plan just before a confirmed operation. If the plan changed, require
    /// the user to see it again instead of installing newly discovered packages.
    public func confirmedDependencies(_ approved: DependencyReport, for workspace: Workspace) async throws -> [Command] {
        guard approved.needsInstall else { return [] }
        let current = try await dependencyReport(for: workspace)
        if let issue = current.proxyIssue { throw Problem(issue) }
        guard approved == current else {
            throw Problem(tr("依赖计划已变化，请重新查看后确认。", "Dependencies changed. Review the updated plan."))
        }
        var commands = current.recipes.map(sourceCommand)
        let standard = current.installs.filter { name in !current.recipes.contains { $0.package == name } }
        try await validateOptNames(standard)
        if !current.targets.isEmpty {
            commands.append(Command(executable, ["install", "--formula", "--only-dependencies"] + current.targets))
        }
        if current.needsCertificateTool {
            commands.append(Command(executable, ["install", "--formula", "--skip-link", "mkcert"]))
        }
        return commands
    }
}
