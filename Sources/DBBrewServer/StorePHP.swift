import Foundation
import BrewCore

extension Store {
    func profile(for php: PHPVersion) -> PHPProfile {
        PHPProfile(root: root, prefix: php.prefix)
    }

    func openPHPCLI(_ php: PHPVersion) async throws {
        guard let brew, installedPHP.contains(where: { $0.prefix == php.prefix }) else {
            throw Problem(tr("未找到所选 PHP。", "The selected PHP installation was not found."))
        }
        let profile = profile(for: php)
        _ = try await profile.load()
        try await PHPTerminal.open(prefix: php.prefix, ini: profile.ini, brewPrefix: brew.prefix)
    }

    private func changePHP(_ php: PHPVersion, title: String,
                           _ action: (PHPProfile, Brew) async throws -> Void) async throws {
        guard busy == nil else {
            throw Problem(tr("操作进行中，请稍后重试。", "Another operation is in progress. Try again later."))
        }
        guard let brew, installedPHP.contains(where: { $0.prefix == php.prefix }),
              brew.installed(php.formula) == php.prefix else {
            throw Problem(tr("PHP 安装已变化，请刷新后再试。", "The PHP installation changed. Refresh and try again."))
        }
        busy = title
        defer {
            busy = nil
            poll()
        }
        try await action(profile(for: php), brew)
    }

    func savePHPIni(_ text: String, replacing old: String, for php: PHPVersion) async throws {
        try await changePHP(php, title: tr("正在检查 php.ini…", "Checking php.ini…")) { profile, brew in
            _ = try await profile.validate(text)
            busy = tr("正在应用 \(php.title) 配置…", "Applying \(php.title) settings…")
            try await workers.apply(text, replacing: old, profile: profile, brew: brew)
        }
    }

    func setPECL(_ package: String, enabled: Bool, for php: PHPVersion) async throws {
        try await changePHP(php, title: tr("正在更新 \(package)…", "Updating \(package)…")) { profile, brew in
            let old = try await profile.load()
            let text = try PECLConfiguration(old).setting(package, enabled: enabled)
            _ = try await profile.validate(text)
            try await workers.apply(text, replacing: old, profile: profile, brew: brew)
        }
    }

    func installPECL(_ release: PECLRelease, options: [String], for php: PHPVersion,
                     approved: PECLPlan? = nil) async throws {
        try await changePHP(php, title: tr("正在核对依赖…", "Verifying dependencies…")) { profile, brew in
            let original = try await profile.load()
            let plan = try await PECLPlan.resolve(release, options: options, profile: profile, brew: brew)
            if let approved {
                guard approved == plan else {
                    throw Problem(tr("依赖计划已变化，请刷新后重新确认。", "Dependencies changed. Refresh and review again."))
                }
            } else if !plan.brewInstalls.isEmpty || !plan.additionalReleases.isEmpty || !plan.graph.enable.isEmpty {
                throw Problem(tr("请先确认需要补齐的依赖。", "Review the required dependencies first."))
            }
            for command in plan.installCommands(using: brew) {
                busy = tr("正在补齐 Homebrew 依赖…", "Installing Homebrew dependencies…")
                try await runner.execute(command, log: profile.log, brew: brew,
                                         label: "brew " + command.arguments.joined(separator: " "))
            }
            try await stage(.pecl(plan), profile: profile, brew: brew, original: original)
        }
    }

    func installBundled(_ names: [String], version: String, for php: PHPVersion) async throws {
        try await changePHP(php, title: tr("正在核对 PHP 版本…", "Checking PHP version…")) { profile, brew in
            let original = try await profile.load()
            let inventory = try await profile.inventory()
            let missing = PHPBundledSource.missing(version: inventory.version, loaded: inventory.modules,
                                                    managed: PECLConfiguration(original).entries)
            guard inventory.version == version, !names.isEmpty, names == missing.filter({ names.contains($0) }) else {
                throw Problem(tr("PHP 或扩展列表已变化，请刷新后重试。", "PHP or its modules changed. Refresh and retry."))
            }
            busy = tr("正在获取并校验 PHP \(version) 源码…", "Verifying PHP \(version) source…")
            let source = try await PHPBundledSource.load(version: version, network: brew.network)
            try await stage(.bundled(names, source), profile: profile, brew: brew, original: original)
        }
    }

    private enum ExtensionInstall {
        case pecl(PECLPlan)
        case bundled([String], PHPBundledSource)
    }

    /// Build and test in dependency order. FPM keeps the previous configuration
    /// until all prerequisites and the requested module have passed validation.
    private func stage(_ install: ExtensionInstall, profile: PHPProfile, brew: Brew, original: String) async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("dbbrew-pecl-\(UUID())")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var staged: [URL] = []
        var committed = false
        defer {
            try? fm.removeItem(at: scratch)
            if !committed {
                for directory in staged { try? fm.removeItem(at: directory) }
            }
        }
        var text = original
        var inventory = try await profile.inventory()
        let steps: [(release: PECLRelease, requirements: [PECLRequirement])]
        switch install {
        case .pecl(let plan):
            steps = plan.graph.steps.map { ($0.release, $0.requirements) }
        case .bundled(let names, let source):
            guard source.version == inventory.version else {
                throw Problem(tr("PHP 版本已变化，请刷新后重试。", "PHP version changed. Refresh and retry."))
            }
            steps = names.map { (PECLRelease(package: $0, version: source.version, stability: "stable"), []) }
        }
        for step in steps {
            try Task.checkCancellation()
            let release = step.release
            let configuration = PECLConfiguration(text)
            try Self.verify(step.requirements, in: inventory, configuration: configuration)
            if case .pecl(let plan) = install, plan.shouldEnable(release.package) {
                text = try configuration.setting(release.package, enabled: true)
                text = PECLConfiguration(text).ordering(step.requirements, before: release.package)
                inventory = try await profile.validate(text)
                continue
            }
            let label = "\(release.package) \(release.version)"
            let build = scratch.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: build, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: build) }
            let modules: [PECLModule]
            switch install {
            case .bundled(_, let source):
                busy = tr("正在编译 \(label)…", "Building \(label)…")
                modules = try await source.build(release.package, prefix: profile.prefix, brew: brew,
                                                 directory: build, log: profile.log)
            case .pecl(let plan):
                let flags = release == plan.release ? plan.options : []
                let native = try PECLLibraries(package: release.package, version: release.version, options: flags, brew: brew, phpPrefix: profile.prefix)
                guard native.missing.isEmpty else {
                    let names = native.missing.joined(separator: ", ")
                    throw Problem(tr("依赖复查未通过，仍缺少 \(names)。", "Still missing required libraries: \(names)."))
                }
                let archive = build.appendingPathComponent("package.tgz")
                busy = tr("正在下载 \(label)…", "Downloading \(label)…")
                try await PECLCatalog(network: brew.network).download(release, phpVersion: inventory.version, to: archive)
                let headers = configuration.entries.filter { $0.enabled && $0.id != release.package.lowercased() }.compactMap { entry -> URL? in
                    guard let folder = entry.files.first?.deletingLastPathComponent(),
                          folder.resolvingSymlinksInPath().deletingLastPathComponent().path == profile.extensions.resolvingSymlinksInPath().path
                    else { return nil }
                    let include = folder.appendingPathComponent("include")
                    return fm.fileExists(atPath: include.path) ? include : nil
                }
                busy = tr("正在编译 \(label)…", "Building \(label)…")
                modules = try await PECLBuild.build(archive: archive, package: release.package, version: release.version,
                    prefix: profile.prefix, brew: brew, directory: build, options: native.buildOptions(flags), log: profile.log,
                    dependencyPrefixes: native.prefixes, extensionIncludes: headers, loadedModules: Set(inventory.modules.keys))
            }
            try Task.checkCancellation()
            busy = tr("正在验证 \(label)…", "Verifying \(label)…")
            let destination = profile.extensions.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            staged.append(destination)
            let files = try Self.copyModules(modules, from: build, to: destination)
            text = try configuration.installing(package: release.package, version: release.version, modules: files)
            text = PECLConfiguration(text).ordering(step.requirements, before: release.package)
            let tested = try await profile.validate(text)
            let names = Set((Array(tested.modules.keys) + tested.zend).map(PECLDependencyGraph.moduleKey))
            let added = names.subtracting((Array(inventory.modules.keys) + inventory.zend).map(PECLDependencyGraph.moduleKey))
            let detected = modules.allSatisfy { names.contains(PECLDependencyGraph.moduleKey($0.name)) }
            let allowAlias: Bool
            if case .pecl = install { allowAlias = !added.isEmpty } else { allowAlias = false }
            guard detected || allowAlias else {
                throw Problem(tr("未检测到 \(label)，已保留原配置。", "\(label) did not load. Previous settings retained."))
            }
            inventory = tested
        }
        busy = tr("正在应用 PHP \(inventory.version) 配置…", "Applying PHP \(inventory.version) settings…")
        try await workers.apply(text, replacing: original, profile: profile, brew: brew)
        committed = true
    }

    private static func verify(_ dependencies: [PECLRequirement], in inventory: PHPProfile.Inventory,
                               configuration: PECLConfiguration) throws {
        let key = PECLDependencyGraph.moduleKey
        for dependency in dependencies {
            let name = key(dependency.name)
            let entry = configuration.entries.first { $0.enabled && key($0.package) == name }
            let aliases = [name] + (entry?.files.map { key($0.deletingPathExtension().lastPathComponent) } ?? [])
            let module = inventory.modules.first { aliases.contains(key($0.key)) }
            let present = module != nil || inventory.zend.contains(where: { aliases.contains(key($0)) })
            let version = module.flatMap { $0.value.isEmpty ? nil : $0.value } ?? entry?.version ?? ""
            guard present ? dependency.allows(version) : dependency.conflicting else {
                throw Problem(tr("PHP 依赖 \(dependency.name) 未通过加载或版本检查。",
                                 "PHP dependency \(dependency.name) failed the load or version check."))
            }
        }
    }

    private static func copyModules(_ modules: [PECLModule], from build: URL, to destination: URL)
        throws -> [(file: URL, isZend: Bool)] {
        let fm = FileManager.default
        // Don't replace a shared object mapped by a live PHP process.
        if let headers = modules.first?.headers {
            try fm.copyItem(at: headers, to: destination.appendingPathComponent("include"))
        }
        return try modules.map { module in
            let source = module.file
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  source.resolvingSymlinksInPath().path.hasPrefix(build.resolvingSymlinksInPath().path + "/") else {
                throw Problem(tr("扩展文件无效。", "Invalid extension file."))
            }
            let target = destination.appendingPathComponent(source.lastPathComponent)
            try fm.copyItem(at: source, to: target)
            return (target, module.isZend)
        }
    }
}
