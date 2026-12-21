import Foundation

/// Immutable approval plan for one PHP installation. Resolving never edits
/// php.ini, downloads sources, or changes any running process.
public struct PECLDependencyGraph: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let release: PECLRelease
        public let requirements: [PECLRequirement]
    }

    public let steps: [Step]
    public let enable: [String]
    public let reused: [String]

    public static func resolve(_ release: PECLRelease, options: [String], catalog: PECLCatalog,
                               inventory: PHPProfile.Inventory, managed: [PECLConfiguration.Entry]) async throws -> Self {
        let resolver = Resolver(catalog: catalog, inventory: inventory, managed: managed)
        var plan = Plan()
        try await resolver.add(release, options: options, to: &plan)
        return try await resolver.solve(plan)
    }

    // Compare names as reported by PHP, PECL, and the installed module file.
    public static func moduleKey(_ name: String) -> String {
        switch name.lowercased() {
        case "zend opcache", "zendopcache": return "opcache"
        case "apcu_bc": return "apc"
        case "libsodium": return "sodium"
        default: return name.lowercased()
        }
    }

    private enum Work {
        case check(PECLRequirement)
        case finish(Step, enable: Bool)
    }

    private struct Plan {
        var work: [Work] = []
        var stack: [String] = []
        var selected: [String: PECLRelease] = [:]
        var constraints: [String: [PECLRequirement]] = [:]
        var steps: [Step] = []
        var enable: [String] = []
        var reused: [String] = []
    }

    /// A resolver lives only as long as one preview. Memoize metadata, but
    /// never carry a previous preview's assumptions across user confirmation.
    private final class Resolver {
        let catalog: PECLCatalog
        let php: String
        var loaded: [String: (name: String, version: String)] = [:]
        var inactive: [String: PECLConfiguration.Entry] = [:]
        var channel: [String]?
        var candidates: [String: [PECLRelease]] = [:]
        var manifests: [String: [PECLRequirement]] = [:]
        var attempts = 0

        init(catalog: PECLCatalog, inventory: PHPProfile.Inventory, managed: [PECLConfiguration.Entry]) {
            self.catalog = catalog
            php = inventory.version
            for (name, version) in inventory.modules { loaded[moduleKey(name)] = (name, version) }
            for name in inventory.zend where loaded[moduleKey(name)] == nil { loaded[moduleKey(name)] = (name, "") }
            for entry in managed {
                let keys = [moduleKey(entry.package)] + entry.files.map { moduleKey($0.deletingPathExtension().lastPathComponent) }
                if entry.enabled {
                    if let module = keys.compactMap({ loaded[$0] }).first {
                        loaded[moduleKey(entry.package)] = (module.name, module.version.isEmpty ? entry.version : module.version)
                    }
                } else if !entry.files.isEmpty && entry.files.allSatisfy(Self.intact) {
                    for key in keys { inactive[key] = entry }
                }
            }
        }

        static func intact(_ file: URL) -> Bool {
            guard file.isFileURL, file.pathExtension == "so",
                  let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            else { return false }
            return info.isRegularFile == true && info.isSymbolicLink == false && (info.fileSize ?? 0) > 0
        }

        func add(_ release: PECLRelease, options: [String], enable: Bool = false, to plan: inout Plan) async throws {
            try Task.checkCancellation()
            guard plan.stack.count < 16, plan.selected.count < 64, attempts < 128 else {
                throw Problem(tr("PECL 依赖过多或嵌套过深，已停止。", "Too many or deeply nested PECL dependencies."))
            }
            attempts += 1
            let key = moduleKey(release.package)
            if manifests[release.id] == nil {
                manifests[release.id] = try await catalog.requirements(release, phpVersion: php)
            }
            var dependencies = manifests[release.id] ?? []
            // An existing binary may have been built with different options.
            // Its manifest still applies, but current source defaults do not.
            let defaults = enable ? [] : PECLDependencyGraph.additional(release, options: options)
            for extra in defaults where
                !dependencies.contains(where: { moduleKey($0.name) == moduleKey(extra.name) && $0.conflicting == extra.conflicting }) {
                dependencies.append(extra)
            }
            plan.stack.append(key)
            plan.selected[key] = release
            let step = Step(release: release, requirements: dependencies)
            plan.work.append(.finish(step, enable: enable))
            for requirement in dependencies.reversed() {
                let name = moduleKey(requirement.package ?? requirement.name)
                plan.constraints[name, default: []].append(requirement)
                plan.work.append(.check(requirement))
            }
        }

        func solve(_ original: Plan) async throws -> PECLDependencyGraph {
            var plan = original
            while let work = plan.work.popLast() {
                try Task.checkCancellation()
                switch work {
                case let .finish(step, enable):
                    plan.stack.removeLast()
                    if enable { plan.enable.append(step.release.package) }
                    plan.steps.append(step)
                case let .check(requirement):
                    let key = moduleKey(requirement.package ?? requirement.name)
                    let constraints = plan.constraints[key] ?? []
                    func allowed(_ version: String) -> Bool { constraints.allSatisfy { $0.allows(version) } }
                    if let selected = plan.selected[key] {
                        if !requirement.conflicting, plan.stack.contains(key) {
                            let chain = (plan.stack + [key]).joined(separator: " → ")
                            throw Problem(tr("PECL 依赖循环", "Circular PECL dependency") + " · " + chain)
                        }
                        guard allowed(selected.version) else { throw conflict(key, selected.version) }
                        continue
                    }
                    if let item = loaded[key] {
                        guard allowed(item.version) else { throw conflict(item.name, item.version) }
                        if !requirement.conflicting && !plan.reused.contains(item.name) { plan.reused.append(item.name) }
                        continue
                    }
                    if requirement.conflicting { continue }
                    if let entry = inactive[key], allowed(entry.version) {
                        let local = PECLRelease(package: entry.package, version: entry.version, stability: "installed")
                        try await add(local, options: [], enable: true, to: &plan)
                        plan.selected[key] = local
                        continue
                    }

                    // Share a version across the whole graph. A later sibling
                    // may constrain an earlier choice, so keep a rollback point.
                    let available = try await versions(for: requirement).filter { allowed($0.version) }
                    var firstFailure: Error?
                    for candidate in available {
                        var branch = plan
                        do {
                            try await add(candidate, options: [], to: &branch)
                            return try await solve(branch)
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            if firstFailure == nil { firstFailure = error }
                            if attempts >= 128 { break }
                        }
                    }
                    if let firstFailure { throw firstFailure }
                    throw Problem(tr("PECL 没有满足 PHP \(php) 和依赖版本要求的 \(key)。",
                                     "No PECL release of \(key) satisfies PHP \(php) and the dependency constraints."))
                }
            }
            return PECLDependencyGraph(steps: plan.steps, enable: plan.enable, reused: plan.reused)
        }

        private func conflict(_ name: String, _ version: String) -> Problem {
            Problem(tr("PHP \(php) 的 \(name) \(version) 与扩展依赖冲突，请先处理该版本。",
                       "\(name) \(version) conflicts with this extension's requirements for PHP \(php)."))
        }

        private func versions(for requirement: PECLRequirement) async throws -> [PECLRelease] {
            let key = moduleKey(requirement.package ?? requirement.name)
            if let found = candidates[key] { return found }
            let package: String
            if let explicit = requirement.package { package = explicit }
            else {
                // PHP's bundled modules cannot be added by downloading a
                // similarly named obsolete package for an earlier PHP series.
                let bundled = ["core", "standard", "date", "pcre", "reflection", "spl", "session", "mbstring", "curl", "hash",
                               "sockets", "openssl", "filter", "ctype", "tokenizer", "xml", "libxml", "mysqli", "mysqlnd"]
                if bundled.contains(key) || (key == "json" && php.hasPrefix("8.")) || (key == "pdo" && !php.hasPrefix("5.0.")) {
                    throw Problem(tr("当前 PHP \(php) 缺少内置模块 \(requirement.name)，请使用含该模块的 PHP。",
                                     "PHP \(php) lacks the bundled \(requirement.name) module. Use a PHP build that provides it."))
                }
                if channel == nil { channel = try await catalog.packages() }
                let alias = key == "apc" && !php.hasPrefix("5.") ? "apcu_bc" : key
                guard let name = channel?.first(where: { $0.lowercased() == alias }) ??
                        channel?.first(where: { moduleKey($0) == key }) else {
                    throw Problem(tr("PHP \(php) 缺少 \(requirement.name)，PECL 未提供对应的扩展包。",
                                     "PHP \(php) lacks \(requirement.name), which is not available from PECL."))
                }
                package = name
            }
            let releases = try await catalog.releases(for: package, phpVersion: php)
            let sorted = releases.sorted { left, right in
                let stable = left.stability == "stable", otherStable = right.stability == "stable"
                if stable != otherStable { return stable }
                return left.version.compare(right.version, options: [.numeric, .caseInsensitive]) == .orderedDescending
            }
            candidates[key] = sorted
            return sorted
        }
    }

    // These configure-time dependencies are absent from the required group
    // in package.xml. Match PECLBuild's last-option-wins behavior.
    private static func additional(_ release: PECLRelease, options: [String]) -> [PECLRequirement] {
        let name = release.package.lowercased()
        func since(_ version: String) -> Bool {
            PECLRequirement(name: name, minimum: version).allows(release.version)
        }
        func enabled(_ feature: String, default fallback: Bool = false) -> Bool {
            for option in options.reversed() {
                let parts = option.lowercased().split(separator: "=", maxSplits: 1)
                guard let flag = parts.first else { continue }
                if flag == "--enable-" + feature || flag == "--with-" + feature {
                    return parts.count == 1 || !["no", "false", "0"].contains(String(parts[1]))
                }
                if flag == "--disable-" + feature || flag == "--without-" + feature { return false }
            }
            return fallback
        }
        var modules: [PECLRequirement] = []
        func need(_ module: String) { modules.append(PECLRequirement(name: module)) }
        if name.hasPrefix("pdo_") { need("PDO") }
        switch name {
        case "redis", "memcached":
            let redis = name == "redis", modern = redis && since("5.3.7")
            if enabled(name + "-session", default: modern || (!redis && since("3.0.0"))) { need("session") }
            if enabled(name + "-json", default: modern) { need("json") }
            if modern { need("hash") }
            for feature in ["igbinary", "msgpack"] where enabled(name + "-" + feature) {
                let minimum = modern && feature == "msgpack" ? "2.0.3" : (!redis && since("3.3.0") ? "2.0" : nil)
                modules.append(PECLRequirement(name: feature, package: feature, minimum: minimum))
            }
        case "memcache":
            if enabled("memcache-session", default: since("8.0")) { need("session") }
        case "event":
            if enabled("event-sockets", default: since("3.1.4")) { need("sockets") }
        case "swoole", "openswoole":
            if enabled("sockets") { need("sockets") }
            if enabled("mysqlnd") { need("mysqlnd") }
            if enabled(name == "swoole" ? "swoole-curl" : "hook-curl") { need("curl") }
            if name == "swoole" {
                if since("6.3.2") { need("json") }
                if ["pgsql", "odbc", "oracle", "sqlite", "firebird"].contains(where: { enabled("swoole-" + $0) }) {
                    need("PDO")
                }
            }
            modules.append(PECLRequirement(name: name == "swoole" ? "openswoole" : "swoole", conflicting: true))
        default: break
        }
        return modules
    }
}
