#if DEBUG
import SwiftUI
import BrewCore

/// Exercise the UI's Store with a disposable workspace. No installs or system configuration.
@MainActor enum StoreAcceptance {
    static func test(phpVersion: String = "8.6.1") async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dbbrew-store-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let original: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { original.apply() }
        let store = Store(root: root)
        var failure: Error?
        do {
            try preferences(store)
            try paths(store)
            try await services(store, version: phpVersion)
        } catch { failure = error }

        // Store actions are asynchronous. Finish any pending launch before stopping its children.
        try await Task { @MainActor in
            try await idle(store)
            try await store.shutdown()
            guard store.runner.active.isEmpty, store.active.isEmpty else {
                throw Problem("FAIL Store cleanup incomplete. Retained \(root.path)")
            }
        }.value
        try fm.removeItem(at: root)
        if let failure { throw failure }
        print("PASS Store shutdown and temporary workspace cleanup")
    }

    private static func rejects(_ name: String, _ action: () throws -> Void) throws {
        do { try action() } catch is Problem { return }
        throw Problem("FAIL Store accepted \(name)")
    }

    private static func preferences(_ store: Store) throws {
        guard store.preferences == AppPreferences(), store.workspace.instances.isEmpty else {
            throw Problem("FAIL unexpected initial workspace")
        }
        var draft = store.preferences
        let mirror = BrewMirror(name: " Demo ", bottles: "https://example.invalid/bottles///")
        try draft.upsert(mirror)
        draft.appearance = .dark
        draft.language = .chinese
        draft.proxy = BrewProxy(enabled: true, kind: .http, ip: "127.0.0.1", port: "8118")
        store.catalogs[.php] = VersionCatalog()
        try store.savePreferences(draft)
        let chinese = Store(root: store.root)
        guard chinese.preferences == draft, chinese.preferences.appearance.scheme == .dark,
              chinese.page.title == "数据库", chinese.preferences.selected.name == "Demo",
              chinese.brew?.network.api == "https://example.invalid/bottles/api",
              chinese.brew?.network.proxy == "http://127.0.0.1:8118", store.catalogs.isEmpty else {
            throw Problem("FAIL dark mode, Chinese or mirror creation")
        }
        var edited = draft.selected
        edited.name = "Local"
        edited.api = "https://example.invalid/metadata/"
        try draft.upsert(edited)
        draft.language = .english
        draft.appearance = .light
        draft.proxy = BrewProxy(enabled: true, kind: .socks5, ip: "::1", port: "8123")
        try store.savePreferences(draft)
        let english = Store(root: store.root)
        guard english.preferences == draft, english.preferences.appearance.scheme == .light,
              english.page.title == "Databases", english.preferences.customMirrors.map(\.id) == [mirror.id],
              english.brew?.network.api == "https://example.invalid/metadata",
              english.brew?.network.proxy == "socks5h://[::1]:8123" else {
            throw Problem("FAIL light mode, English or mirror edit")
        }
        for proxy in [BrewProxy(enabled: true, ip: "127.0.0.256"), BrewProxy(enabled: true, port: "65536")] {
            var bad = draft
            bad.proxy = proxy
            try rejects("invalid proxy") { try store.savePreferences(bad) }
        }
        guard try AppPreferences.load(from: store.root) == draft, store.preferences == draft,
              store.brew?.network == english.brew?.network else { throw Problem("FAIL invalid proxy changed settings") }
        draft.removeMirror(mirror.id)
        draft.proxy = BrewProxy()
        draft.appearance = .system
        draft.language = .system
        try store.savePreferences(draft)
        guard try AppPreferences.load(from: store.root) == AppPreferences(), store.brew?.network == BrewNetwork()
        else { throw Problem("FAIL restoring system preferences") }
        print("PASS Store appearance, language, mirror add/edit/remove and proxy validation across reopen")
    }

    private static func port(excluding used: Set<Int> = []) throws -> Int {
        for _ in 0..<100 {
            let number = Int.random(in: 20000...48000)
            if !used.contains(number), (try? Loopback.check([number])) != nil { return number }
        }
        throw Problem("FAIL no free local ports")
    }

    private static func paths(_ store: Store) throws {
        let fm = FileManager.default
        let original = store.root.appendingPathComponent("已有 数据")
        let file = original.appendingPathComponent("keep.txt")
        let alias = store.root.appendingPathComponent("alias")
        let replacement = store.root.appendingPathComponent("新目录")
        let token = UUID().uuidString
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        try token.write(to: file, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: alias, withDestinationURL: original)
        var db = Instance(engine: .redis, name: "Test data", port: try port(), directory: original.path)
        try store.save(store.workspace.replacing(db))
        if let prefix = store.brew?.installed("redis") {
            try rejects("unmanaged database directory") {
                _ = try Database.prepare(kind: .redis, prefix: prefix, data: original,
                                         runtime: store.runtime(db), port: db.port)
            }
        }
        let nested = Instance(engine: .redis, name: "Nested", port: try port(excluding: [db.port]),
                              directory: alias.appendingPathComponent("child").path)
        try rejects("overlapping data through a symlink") { try store.save(store.workspace.replacing(nested)) }
        db.directory = replacement.path
        try store.save(store.workspace.replacing(db))
        store.remove(db)
        guard store.problem == nil, try Workspace.load(from: store.root).instances.isEmpty,
              try String(contentsOf: file) == token, try fm.contentsOfDirectory(atPath: original.path) == ["keep.txt"],
              !fm.fileExists(atPath: replacement.path) else { throw Problem("FAIL data directory protection") }
        print("PASS Store rejects overlapping paths and preserves files when editing and removing services")
    }

    private static func idle(_ store: Store) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 50_000_000) }
        store.poll()
    }

    private static func wait(_ store: Store) async throws {
        try await idle(store)
        if let message = store.problem { throw Problem("FAIL Store · \(message)") }
    }

    @discardableResult
    private static func processes(_ store: Store, _ services: [Instance], php: Int) throws -> Set<UUID> {
        let visible = Set(services.map(\.id))
        let running = store.runner.active
        let hidden = running.subtracting(visible)
        guard store.active == visible, running.isSuperset(of: visible), hidden.count == php else {
            throw Problem("FAIL expected \(visible.count) visible services and \(php) hidden PHP processes, got \(store.active.count) visible / \(running.count) total")
        }
        return hidden
    }

    private static func http(_ store: Store, folder: URL, hosts: [String], version: String) throws -> Instance {
        let used = Set(store.workspace.instances.flatMap(\.ports))
        var item = store.make(.nginx)
        item.formula = "nginx"
        item.port = try port(excluding: used)
        item.tlsPort = try port(excluding: used.union([item.port]))
        item.sites = hosts.map { Site(host: $0, root: folder.path, php: "php@\(version)") }
        try store.save(store.workspace.replacing(item))
        return item
    }

    private static func services(_ store: Store, version: String) async throws {
        let fm = FileManager.default
        guard let brew = store.brew, let prefix = brew.installed("php@\(version)"),
              let other = ["8.5.12", "8.6.1", "8.6.0"].first(where: {
                  guard let candidate = brew.installed("php@\($0)") else { return false }
                  return candidate.path != prefix.path
              }) else { throw Problem("FAIL Store test requires PHP \(version) and a second installed PHP release") }
        let folder = store.root.appendingPathComponent("站点 Site")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let script = folder.appendingPathComponent("index.php")
        let token = UUID().uuidString
        let source = "<?php echo '\(token)-' . $_SERVER['SERVER_NAME'] . '-' . PHP_VERSION . '-' . PHP_SAPI;"
        try source.write(to: script, atomically: true, encoding: .utf8)
        try token.write(to: folder.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        var web = try http(store, folder: folder, hosts: ["store.test", "alias.test"], version: version)
        web.name = "Edited Nginx"
        try store.save(store.workspace.replacing(web))
        var peer = try http(store, folder: folder, hosts: ["peer.test"], version: version)
        let snapshot = store.workspace
        var conflicting = web
        conflicting.port = peer.port
        try rejects("duplicate port") { try store.save(snapshot.replacing(conflicting)) }
        let reopened = Store(root: store.root)
        guard reopened.problem == nil, reopened.workspace == snapshot, snapshot.instances == [web, peer],
              reopened.missing(for: web) == nil else { throw Problem("FAIL reload or missing nginx / php@\(version)") }
        print("PASS Store persists HTTP sites with direct PHP versions and rejects duplicate ports")

        store.start(web)
        try await wait(store)
        let shared = try processes(store, [web], php: 1)
        try request(web, token: token, root: store.root)
        // The proxy preflight checks TCP reachability only. Use our own listener, never a real proxy.
        let probe = BrewNetwork(proxy: "http://127.0.0.1:\(web.port)")
        guard await probe.proxyIssue() == nil else { throw Problem("FAIL reachable loopback port rejected") }
        store.start(peer)
        try await wait(store)
        guard try processes(store, [web, peer], php: 1) == shared else { throw Problem("FAIL PHP was not shared") }
        try request(peer, token: token, root: store.root)
        var modified = web
        modified.name += " while running"
        try rejects("editing a running service") { try store.save(snapshot.replacing(modified)) }
        let pid = store.runtime(web).appendingPathComponent("nginx.pid")
        let before = try String(contentsOf: pid)
        store.restart(web)
        try await wait(store)
        guard try String(contentsOf: pid) != before, try processes(store, [web, peer], php: 1) == shared else {
            throw Problem("FAIL Nginx restart")
        }
        try request(web, token: token, root: store.root)
        try request(peer, token: token, root: store.root)
        print("PASS Three domains on two Nginx services share PHP \(version) across restart")

        store.stop(peer)
        try await wait(store)
        guard try processes(store, [web], php: 1) == shared else { throw Problem("FAIL shared PHP stopped early") }
        peer.sites[0].php = "php@\(other)"
        peer.sites.append(Site(host: "shared.peer.test", root: folder.path, php: "php@\(version)"))
        try store.save(store.workspace.replacing(peer))
        guard try Workspace.load(from: store.root).instances.contains(peer) else { throw Problem("FAIL PHP switch not saved") }
        store.start(peer)
        try await wait(store)
        guard try processes(store, [web, peer], php: 2).isSuperset(of: shared) else {
            throw Problem("FAIL switching PHP interrupted another HTTP service")
        }
        try request(web, token: token, root: store.root)
        try request(peer, token: token, root: store.root)
        store.stop(peer)
        try await wait(store)
        guard try processes(store, [web], php: 1) == shared else { throw Problem("FAIL unused PHP was not released") }
        print("PASS PHP \(version) and \(other) serve independent responses and stop separately")

        // Fail after acquiring a second version, without touching any non-test path.
        let broken = try http(store, folder: folder, hosts: ["broken.test"], version: other)
        let blocked = store.runtime(broken).appendingPathComponent("nginx.conf")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data().write(to: blocked.appendingPathComponent("keep"))
        store.start(broken)
        try await idle(store)
        guard store.problem != nil, !Loopback.available(broken.port), try processes(store, [web], php: 1) == shared else {
            throw Problem("FAIL Nginx launch rollback")
        }
        store.problem = nil
        store.remove(broken)
        try request(web, token: token, root: store.root)
        print("PASS Failed Nginx launch leaves no orphan PHP and preserves the running site")

        store.stop(web)
        try await wait(store)
        try processes(store, [], php: 0)
        guard !Loopback.available(web.port), await probe.proxyIssue() != nil else { throw Problem("FAIL HTTP still listening") }
        print("PASS Last HTTP service releases its PHP process")
        print("PASS proxy preflight detects open and closed loopback ports")

        peer.sites = [Site(host: "static.test", root: folder.path, php: "")]
        try store.save(store.workspace.replacing(peer))
        store.start(peer)
        try await wait(store)
        try processes(store, [peer], php: 0)
        try request(peer, token: token, root: store.root)
        store.stop(peer)
        try await wait(store)
        try processes(store, [], php: 0)
        store.remove(web)
        store.remove(peer)
        guard store.problem == nil, try Workspace.load(from: store.root).instances.isEmpty,
              try String(contentsOf: script) == source else { throw Problem("FAIL removing services or retaining site files") }
        print("PASS Static sites run without PHP and removing configurations preserves files")

        // Opening a workspace from the old manager must not rewrite it or reserve its old port.
        var legacy = Instance(engine: .php, name: "Legacy", port: web.port)
        legacy.formula = "php@\(version)"
        var old = web
        old.sites[0].php = legacy.key
        try store.save(Workspace(instances: [legacy, old]))
        let persisted = try Data(contentsOf: store.root.appendingPathComponent("workspace.json"))
        guard store.workspace.services == [web], store.installedPHP.contains(where: { $0.formula == legacy.formula }),
              store.phpVersion(legacy.key)?.version == version else { throw Problem("FAIL legacy PHP mapping") }
        store.start(old)
        try await wait(store)
        try processes(store, [old], php: 1)
        try request(web, token: token, root: store.root)
        // Simulate an HTTP process exiting outside the normal Store.stop flow.
        try await store.runner.stop(old)
        store.poll()
        try await idle(store)
        guard store.problem != nil,
              try Data(contentsOf: store.root.appendingPathComponent("workspace.json")) == persisted else {
            throw Problem("FAIL legacy workspace changed or HTTP exit went unnoticed")
        }
        try processes(store, [], php: 0)
        store.problem = nil
        print("PASS Legacy UUID and version share one PHP process, old port is free, unexpected HTTP exit releases PHP")

        // Leave a live pair for the common shutdown path, just like quitting the app.
        try store.save(Workspace(instances: [web]))
        store.start(web)
        try await wait(store)
        try processes(store, [web], php: 1)
    }

    private static func request(_ web: Instance, token: String, root: URL) throws {
        for site in web.sites {
            let expected = site.php.isEmpty ? token : "\(token)-\(site.host)-\(site.php.dropFirst(4))-fpm-fcgi"
            try request(host: site.host, port: web.port, expected: expected, root: root)
        }
    }

    private static func request(host: String, port: Int, expected: String, root: URL) throws {
        let response = root.appendingPathComponent("response-\(UUID())")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        p.currentDirectoryURL = root
        p.arguments = ["-q", "--noproxy", "*", "--max-time", "5", "--silent", "--fail",
                       "--resolve", "\(host):\(port):127.0.0.1", "--output", response.path, "http://\(host):\(port)/"]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, try String(contentsOf: response) == expected else {
            throw Problem("FAIL unexpected response from \(host) on port \(port)")
        }
    }
}
#endif
