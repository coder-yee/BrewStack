import Foundation

/// A narrowly scoped source build for the OpenSSL 4 / libevent dependency chain.
/// Reuse concrete installed paths, never switch an opt link to satisfy a build.
struct CacheBuild: Equatable, Sendable {
    let reused: [String]
    let event: LocalRecipe?
    let server: LocalRecipe
}

extension Brew {
    func ensureNewNames(_ names: [String]) throws {
        let fm = FileManager.default
        for name in names {
            guard name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9@+._-]*/#) != nil, !name.contains("..") else {
                throw Problem(tr("无法核对 Homebrew 名称。", "Could not validate the Homebrew name."))
            }
            for folder in ["Cellar", "opt", "var/homebrew/linked"] {
                let path = prefix.appendingPathComponent(folder + "/" + name).path
                if fm.fileExists(atPath: path) || (try? fm.destinationOfSymbolicLink(atPath: path)) != nil {
                    throw Problem(tr("已保留本机的 \(name) 和已有链接，无法以相同名称覆盖安装。",
                                     "The local \(name) and its links are protected. Cannot overwrite that name."))
                }
            }
        }
    }

    /// A formula's opt aliases and former names can be rewritten even with --skip-link.
    func validateOptNames(_ packages: [String]) async throws {
        guard !packages.isEmpty else { return }
        let short = packages.compactMap { $0.split(separator: "/").last.map(String.init) }
        try ensureNewNames(short)
        let data = try await readMetadata(["info", "--json=v2", "--formula"] + short, dependencyCheck: true)
        struct Envelope: Decodable {
            struct Record: Decodable {
                let name: String?
                let full_name: String
                let aliases: [String]?
                let oldnames: [String]?
                let disabled: Bool?
            }
            let formulae: [Record]
        }
        let entries = try JSONDecoder().decode(Envelope.self, from: data).formulae
        for name in short {
            guard let entry = entries.first(where: {
                ($0.name ?? String($0.full_name.split(separator: "/").last ?? "")) == name
                    || $0.aliases?.contains(name) == true
            }), entry.disabled != true else {
                throw Problem(tr("无法核对 \(name) 的链接，已停止安装。", "Cannot verify links for \(name). Installation stopped."))
            }
            let actual = entry.name ?? String(entry.full_name.split(separator: "/").last ?? "")
            try ensureNewNames([actual] + (entry.aliases ?? []) + (entry.oldnames ?? []))
        }
    }

    func library(_ rack: String, series: String?, files: [String], executable: String? = nil) -> URL? {
        let fm = FileManager.default
        let base = prefix.resolvingSymlinksInPath()
        let cellar = base.appendingPathComponent("Cellar/" + rack, isDirectory: true)
        guard cellar.resolvingSymlinksInPath().path == cellar.path else { return nil }
        let linked = base.appendingPathComponent("opt/" + rack).resolvingSymlinksInPath()
        let folders = ((try? fm.contentsOfDirectory(atPath: cellar.path)) ?? [])
            .map { cellar.appendingPathComponent($0, isDirectory: true) }
        let sorted = folders.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
        return ([linked] + sorted).first { dir in
            guard dir.deletingLastPathComponent().path == cellar.path,
                  dir.resolvingSymlinksInPath().path == dir.path,
                  dir.lastPathComponent.wholeMatch(of: #/[0-9]+(?:[.-][0-9]+)*(?:_[0-9]+)?/#) != nil,
                  series == nil || dir.lastPathComponent.hasPrefix(series! + ".") else { return false }
            let receipt = dir.appendingPathComponent("INSTALL_RECEIPT.json")
            if fm.fileExists(atPath: receipt.path) || rack.hasPrefix("dbbrew-") {
                guard let bytes = try? Data(contentsOf: receipt),
                      let info = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let source = info["source"] as? [String: Any],
                      let tap = source["tap"] as? String,
                      tap == (rack.hasPrefix("dbbrew-") ? "dbbrew/local" : "homebrew/core") else { return false }
            }
            if let executable, !fm.isExecutableFile(atPath: dir.appendingPathComponent(executable).path) { return false }
            return files.allSatisfy { relative in
                let file = dir.appendingPathComponent(relative).resolvingSymlinksInPath()
                return file.path.hasPrefix(dir.path + "/") && fm.isReadableFile(atPath: file.path)
            }
        }
    }

    func cacheBuild(for target: String, changes: DependencyChanges) async throws -> CacheBuild? {
        guard target == "memcached",
              Set(changes.upgrades + changes.installs).isSubset(of: ["ca-certificates", "openssl@4", "pkgconf", "libevent"]),
              let ssl = library("openssl@4", series: "4", files: ["include/openssl/ssl.h", "lib/libssl.dylib", "lib/libcrypto.dylib"]),
              let pkg = library("pkgconf", series: nil, files: ["bin/pkg-config"], executable: "bin/pkg-config") else { return nil }
        let info = try await readMetadata(["info", "--json=v2", "--formula", "memcached", "libevent"], dependencyCheck: true)
        let eventFiles = ["include/event2/event.h", "lib/libevent.dylib"]
        let event = try LocalRecipe.make(package: "libevent", info: info, openssl: ssl, pkgconf: pkg, libevent: nil)
        let existing = library("libevent", series: "2.1", files: eventFiles)
            ?? library(event.name, series: "2.1", files: eventFiles)
        let location = existing ?? prefix.appendingPathComponent("Cellar/\(event.name)/\(event.version)", isDirectory: true)
        if existing == nil { try ensureNewNames([event.name]) }
        let server = try LocalRecipe.make(package: "memcached", info: info, openssl: ssl, pkgconf: pkg, libevent: location)
        try ensureNewNames([server.name])
        var reused = ["openssl@4 " + ssl.lastPathComponent, "pkgconf " + pkg.lastPathComponent]
        if let existing { reused.append("libevent " + existing.lastPathComponent) }
        if let cert = library("ca-certificates", series: nil, files: ["share/ca-certificates/cacert.pem"]) {
            reused.append("ca-certificates " + cert.lastPathComponent)
        }
        return CacheBuild(reused: reused, event: existing == nil ? event : nil, server: server)
    }

    func sourceCommand(_ recipe: LocalRecipe) -> Command {
        var arguments = ["install", "--formula", "--skip-link"]
        #if DEBUG
        if ProcessInfo.processInfo.environment["DBBREW_KEEP_BUILD"] == recipe.package {
            arguments.append("--keep-tmp")
        }
        #endif
        return Command(executable, arguments + ["dbbrew/local/" + recipe.name], recipe: recipe)
    }

    /// Use a versioned, unlinked formula when homebrew/core would replace installed kegs.
    /// Additional build resources are private to this build, never separate global installs.
    func compatibleRecipe(for name: String, request: String, refresh: Bool = false) async throws -> LocalRecipe? {
        guard let wanted = Formula(request), wanted.tap == nil,
              ["php", "redis", "nginx", "postgresql@19", "mysql", "mariadb"].contains(name) else { return nil }
        let extras = ["php": ["oniguruma"], "nginx": ["pcre2"]]
        var data = try await readMetadata(["info", "--json=v2", "--formula", name] + (extras[name] ?? []),
                                         dependencyCheck: true)
        // The per-OS package index can lag the official release by a patch.
        // Never query online during a launch check or substitute an unrelated patch.
        if refresh, name == "php", let current = try? await RemoteVersions.stablePHP(network: network) {
            data = try Self.selectPHP(cached: data, current: current, wanted: wanted)
        }
        try Task.checkCancellation()
        guard let recipe = try unixRecipe(for: name, info: data) ?? binaryRecipe(for: name, info: data),
              recipe.package == wanted.family, wanted.accepts(recipe.version) else { return nil }
        try ensureNewNames([recipe.name])
        return recipe
    }

    static func selectPHP(cached: Data, current: Data, wanted: Formula) throws -> Data {
        guard let original = try JSONSerialization.jsonObject(with: cached) as? [String: Any],
              var items = original["formulae"] as? [[String: Any]],
              let index = items.firstIndex(where: { $0["name"] as? String == "php" }),
              let old = (items[index]["versions"] as? [String: Any])?["stable"] as? String,
              let entry = try JSONSerialization.jsonObject(with: current) as? [String: Any],
              entry["name"] as? String == "php", entry["tap"] as? String == "homebrew/core",
              let next = (entry["versions"] as? [String: Any])?["stable"] as? String,
              wanted.family == "php", wanted.accepts(next),
              next.compare(old, options: .numeric) == .orderedDescending else { return cached }
        items[index] = entry
        return try JSONSerialization.data(withJSONObject: ["formulae": items])
    }
}

extension Runner {
    /// Called only for a reviewed install. No tap is created by the launch check.
    func prepare(_ recipe: LocalRecipe, log: URL, brew: Brew) async throws {
        try brew.ensureNewNames([recipe.name])
        let location = try await localTap("local", log: log, brew: brew)
        let file = location.appendingPathComponent(recipe.name + ".rb")
        let bytes = Data(recipe.ruby.utf8)
        if FileManager.default.fileExists(atPath: file.path) {
            let conflict = Problem(tr("同名本地配方已存在，未覆盖。", "An existing local formula has a different definition."))
            guard file.resolvingSymlinksInPath().path == file.path,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw conflict }
            let existing = try Data(contentsOf: file)
            if existing == bytes { return }
            guard recipe.matchesPreviousPHPRecipe(existing) else { throw conflict }
            try brew.ensureNewNames([recipe.name])
            try bytes.write(to: file, options: .atomic)
        } else {
            try bytes.write(to: file, options: .withoutOverwriting)
        }
    }

    func localTap(_ tap: String, log: URL, brew: Brew) async throws -> URL {
        let fm = FileManager.default
        let repo = brew.executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let location = repo.appendingPathComponent("Library/Taps/dbbrew/homebrew-" + tap)
        let formulas = location.appendingPathComponent("Formula")
        let marker = location.appendingPathComponent(".dbbrew-managed")
        let unsafe = Problem(tr("无法安全使用本地 Tap dbbrew/\(tap)，已停止安装。",
                                "Cannot safely use the dbbrew/\(tap) tap. Installation stopped."))
        guard location.deletingLastPathComponent().resolvingSymlinksInPath().path == location.deletingLastPathComponent().path,
              (try? fm.destinationOfSymbolicLink(atPath: location.path)) == nil else { throw unsafe }
        if !fm.fileExists(atPath: location.path) {
            try await execute(Command(brew.executable, ["tap-new", "--no-git", "dbbrew/" + tap]),
                              log: log, brew: brew, label: "brew tap-new --no-git dbbrew/" + tap)
            guard location.resolvingSymlinksInPath().path == location.path else { throw unsafe }
            try Data("DB Brew Server\n".utf8).write(to: marker, options: .withoutOverwriting)
        }
        guard marker.resolvingSymlinksInPath().path == marker.path,
              (try? String(contentsOf: marker)) == "DB Brew Server\n",
              formulas.resolvingSymlinksInPath().path == formulas.path, fm.fileExists(atPath: formulas.path) else { throw unsafe }
        return formulas
    }
}

extension Brew {
    /// An installed release can legitimately depend on older libraries than
    /// today's core formula. Its receipt records those actual runtime dependencies.
    func missingRuntimeDependencies(in keg: URL) -> [String] {
        let receipt = keg.appendingPathComponent("INSTALL_RECEIPT.json")
        guard let data = try? Data(contentsOf: receipt),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dependencies = info["runtime_dependencies"] as? [[String: Any]] else { return [] }
        return dependencies.compactMap { dependency in
            guard let full = dependency["full_name"] as? String, let name = full.split(separator: "/").last,
                  name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9@+_.-]*/#) != nil else { return nil }
            let opt = prefix.appendingPathComponent("opt/" + name)
            return FileManager.default.fileExists(atPath: opt.path) ? nil : String(name)
        }
    }

    /// Every service install goes through the same preflight as the dependency dialog.
    public func protectedInstallationPlan(_ request: String) async throws -> [Command] {
        let archive = PHPSourceArchive(urlString: request)
        let target = archive?.formula ?? request
        let phpVersion = archive?.version ?? PHPRelease.requested(request)
        if let version = phpVersion {
            guard installed(target) == nil else { return [] }
            // An explicit source URL must never fall back to a tap, another
            // archive format, or a different release. The legacy build also
            // requires our OpenSSL 3 compatibility patch.
            let sourceOnly = archive != nil || version == PHPRelease.legacyVersion
            let format = archive?.format ?? (version == PHPRelease.legacyVersion ? .gz : .xz)
            if canBuildPHP(version) {
                if let sha = try? await PHPRelease.checksum(for: version, network: network, format: format) {
                    try Task.checkCancellation()
                    let recipe = try phpReleaseRecipe(version, sha256: sha, format: format)
                    guard installed(target) == nil else { return [] }
                    try ensureNewNames([recipe.name])
                    return [sourceCommand(recipe)]
                }
                try Task.checkCancellation()
                if sourceOnly { throw PHPRelease.unavailable(version) }
            } else if sourceOnly { throw PHPRelease.missingTools(version) }
            // A current Brew formula may already provide the exact patch as a bottle.
        }
        let plan = try await installationPlan(request)
        guard let last = plan.last, let name = last.arguments.last, let ref = Formula(name) else { return [] }
        if request == "mongodb-community", let recipe = try binaryRecipe(for: request, info: Data()) {
            try ensureNewNames([recipe.name])
            return [sourceCommand(recipe)]
        }
        if last.arguments.first == "version-install", let version = ref.exactVersion {
            try Task.checkCancellation()
            if let phpVersion {
                if !canBuildPHP(phpVersion) { throw PHPRelease.missingTools(phpVersion) }
                throw PHPRelease.unavailable(phpVersion)
            }
            // version-install invokes an internal, linked install. Separate the two
            // steps so the exact keg can be installed without linking executables.
            try ensureNewNames([ref.name])
            return [Command(executable, ["extract", "--version=" + version, ref.family, "dbbrew/versions"]),
                    Command(executable, ["install", "--formula", "--skip-link", "dbbrew/versions/" + ref.name])]
        }
        if ref.tap == nil {
            let target = name == "postgresql" ? try await dependencyTarget(name) : name
            let result = try await changes(for: target)
            if !result.upgrades.isEmpty {
                if let build = try await cacheBuild(for: name, changes: result),
                   let requested = Formula(request), requested.accepts(build.server.version) {
                    var sources = [Command]()
                    if let event = build.event { sources.append(sourceCommand(event)) }
                    sources.append(sourceCommand(build.server))
                    return sources
                }
                if let recipe = try await compatibleRecipe(for: target, request: request, refresh: true) {
                    return [sourceCommand(recipe)]
                }
                let conflict = result.upgrades.joined(separator: ", ")
                throw Problem(tr("安装需要替换已有依赖（\(conflict)），已停止。", "Installation would replace existing dependencies (\(conflict)). Stopped."))
            }
            try await validateOptNames(result.installs + [name])
        } else {
            // The approved tap may not yet exist. Never probe it by running an
            // install dry run before the user has explicitly approved this tap.
            try ensureNewNames([ref.name])
        }
        return Array(plan.dropLast()) + [Command(executable, ["install", "--formula", "--skip-link", name])]
    }
}
