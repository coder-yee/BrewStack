import Foundation

/// Snapshot presented before installation. Any new prerequisite invalidates
/// approval, including a dependency introduced by an updated Homebrew formula.
public struct PECLPlan: Equatable, Sendable {
    public let graph: PECLDependencyGraph
    public let release: PECLRelease
    public let options: [String]
    public let brewTargets: [String]
    public let brewInstalls: [String]
    public let reusedLibraries: [String]
    var recipes: [LocalRecipe] = []

    public var buildsImageMagick: Bool { recipes.contains { $0.package == "imagemagick" } }

    public func shouldEnable(_ package: String) -> Bool {
        graph.enable.contains { $0.caseInsensitiveCompare(package) == .orderedSame }
    }

    public var additionalReleases: [PECLRelease] {
        graph.steps.dropLast().map(\.release).filter { !shouldEnable($0.package) }
    }

    public static func resolve(_ release: PECLRelease, options: [String], profile: PHPProfile,
                               brew: Brew) async throws -> Self {
        let fm = FileManager.default
        for path in ["bin/phpize", "bin/php-config", "include/php/main/php.h"] {
            let file = profile.prefix.appendingPathComponent(path)
            guard fm.isReadableFile(atPath: file.path), !path.hasPrefix("bin/") || fm.isExecutableFile(atPath: file.path) else {
                throw Problem(tr("该 PHP 缺少 \(path)，请安装包含开发工具的 PHP。",
                                 "Missing \(path). Install PHP with its development tools."))
            }
        }
        _ = try PECLBuild.arguments(defaults: [], options: options,
                                    phpConfig: profile.prefix.appendingPathComponent("bin/php-config"))
        let sdk = try PECLBuild.toolchain().sdk
        let inventory = try await profile.inventory()
        let entries = PECLConfiguration(try await profile.load()).entries
        let key = PECLDependencyGraph.moduleKey(release.package)
        if (Array(inventory.modules.keys) + inventory.zend).contains(where: { PECLDependencyGraph.moduleKey($0) == key }),
           !entries.contains(where: { $0.id == release.package.lowercased() && $0.enabled }) {
            throw Problem(tr("\(release.package) 已由 PHP 内置或通过其他配置加载。请避免重复安装。",
                             "\(release.package) is built in or loaded by another configuration. Cannot load a second copy."))
        }
        let graph = try await PECLDependencyGraph.resolve(release, options: options, catalog: PECLCatalog(network: brew.network),
                                                          inventory: inventory, managed: entries)
        var targets = Set<String>(), reused = Set<String>()
        for step in graph.steps where !graph.enable.contains(where: { $0.lowercased() == step.release.package.lowercased() }) {
            let libraries = try PECLLibraries(package: step.release.package, version: step.release.version,
                                             options: step.release == release ? options : [], brew: brew, phpPrefix: profile.prefix, sdk: sdk)
            targets.formUnion(libraries.missing)
            reused.formUnion(libraries.reused)
        }
        let installs = try await brew.peclInstallPreview(targets.sorted())
        return Self(graph: graph, release: release, options: options, brewTargets: targets.sorted(),
                    brewInstalls: installs.names, reusedLibraries: reused.sorted(), recipes: installs.recipes)
    }

    public func installCommands(using brew: Brew) -> [Command] {
        var commands = recipes.map { brew.sourceCommand($0) }
        let local = Set(recipes.map(\.package))
        let standard = brewTargets.filter { !local.contains($0) }
        if !standard.isEmpty {
            commands.append(Command(brew.executable, ["install", "--formula", "--skip-link"] + standard))
        }
        return commands
    }
}

extension Brew {
    // Only compiled-in formula names from PECLLibraries reach this method.
    func peclInstallPreview(_ targets: [String]) async throws -> (names: [String], recipes: [LocalRecipe]) {
        guard !targets.isEmpty else { return ([], []) }
        var packages = Set<String>()
        var recipes = [LocalRecipe]()
        do {
            try ensureNewNames(targets)
            for name in targets {
                let result = try await changes(for: name)
                if !result.upgrades.isEmpty {
                    if let recipe = try await peclSourceRecipe(name, upgrades: result.upgrades) {
                        try ensureNewNames([recipe.name])
                        recipes.append(recipe)
                        continue
                    }
                    let changes = result.upgrades.joined(separator: ", ")
                    throw Problem(tr("需要升级 \(changes)，已停止以保留原版本和链接。",
                                     "Would upgrade \(changes). Stopped to protect installed versions and links."))
                }
                packages.insert(name)
                packages.formUnion(result.installs)
            }
            try await validateOptNames(packages.sorted())
        } catch is CancellationError { throw CancellationError() }
        catch {
            let names = targets.joined(separator: ", ")
            throw Problem(tr("缺少 \(names)。", "Missing \(names).") + " " + error.localizedDescription)
        }
        return (packages.sorted() + recipes.map { "dbbrew/local/" + $0.name }, recipes)
    }
}

#if DEBUG
extension PECLPlan {
    public static func sample(_ release: PECLRelease) -> PECLPlan {
        Self(graph: PECLDependencyGraph(steps: [.init(release: release, requirements: [])], enable: [], reused: []),
             release: release, options: [], brewTargets: ["imagemagick"], brewInstalls: ["imagemagick"],
             reusedLibraries: ["autoconf 2.73", "pkgconf 3.0.8"])
    }
}
#endif
