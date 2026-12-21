import XCTest
@testable import BrewCore

final class WorkspaceTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dbbrew-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testSiteVersionPinsAndLegacyReferences() throws {
        let old = Instance(engine: .php, name: "Legacy", port: 9000)
        var web = Instance(engine: .nginx, name: "Web", port: 9000)
        web.sites = [Site(host: "old.test", root: root.path, php: old.key),
                     Site(host: "pin.test", root: root.path, php: "php@8.5.12"),
                     Site(host: "tap.test", root: root.path, php: "vendor/tools/php@8.3.4")]
        let original = Workspace(instances: [old, web])
        try original.save(to: root)
        let reopened = try Workspace.load(from: root)
        XCTAssertEqual(reopened, original)
        XCTAssertEqual(reopened.services.count, 1)
        XCTAssertEqual(reopened.services.first?.sites.map(\.php), ["php", "php@8.5.12", "vendor/tools/php@8.3.4"])
        try Web.validate(web.sites)
        for invalid in ["nginx", "pending", "php@8.5.12; echo", "../tap/php@8.5"] {
            web.sites[1].php = invalid
            XCTAssertThrowsError(try original.replacing(web).validate())
            XCTAssertThrowsError(try Web.validate(web.sites))
        }
    }

    func testVersionsPortsAndSiteLinksSurviveReopen() throws {
        var workspace = Workspace()
        let db = workspace.make(.mysql, root: root)
        workspace.instances.append(db)
        var second = workspace.make(.mysql, root: root)
        second.formula = "mysql"
        second.directory = root.appendingPathComponent("自选 文件夹").path
        workspace.instances.append(second)
        let php = workspace.make(.php, root: root)
        workspace.instances.append(php)
        var other = workspace.make(.php, root: root)
        other.formula = "php@8.3"
        workspace.instances.append(other)
        var web = workspace.make(.nginx, root: root)
        web.sites = [Site(host: "shop.test", root: root.path, php: other.key)]
        workspace.instances.append(web)
        var extra = workspace.make(.nginx, root: root)
        extra.formula = "nginx@1.26.3"
        extra.sites = [Site(host: "shop.test", root: root.path, php: "")]
        workspace.instances.append(extra)
        try workspace.save(to: root)
        let reopened = try Workspace.load(from: root)
        XCTAssertEqual(reopened, workspace)
        XCTAssertEqual(reopened.dependencies(of: web), [other])
        XCTAssertTrue(reopened.dependencies(of: extra).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.directory))
        XCTAssertEqual([db.port, second.port, php.port, other.port, web.port, extra.port, extra.tlsPort],
                       [3306, 3307, 9000, 9001, 80, 8080, 8443])
        workspace.instances.removeAll { $0.id == other.id }
        XCTAssertThrowsError(try workspace.save(to: root))
        XCTAssertEqual(try Workspace.load(from: root), reopened)
    }

    func testMemcachedDefaultsAndCustomCacheSurviveReopenWithoutDataDirectories() throws {
        var workspace = Workspace()
        let first = workspace.make(.memcached, root: root)
        XCTAssertTrue(first.engine.isDatabase)
        XCTAssertFalse(first.engine.usesDataDirectory)
        XCTAssertEqual(first.formula, "memcached")
        XCTAssertEqual(first.cacheMB, 64)
        XCTAssertEqual(first.listeningPorts, [11211])
        XCTAssertTrue(first.directory.isEmpty)
        workspace.instances.append(first)
        var second = workspace.make(.memcached, root: root)
        XCTAssertEqual(second.port, 11212)
        second.cacheMB = 192
        second.port = 11555
        workspace.instances.append(second)
        try workspace.save(to: root)
        let reopened = try Workspace.load(from: root)
        XCTAssertEqual(reopened, workspace)
        XCTAssertEqual(reopened.instances.map(\.cacheMB), [64, 192])
        XCTAssertEqual(reopened.instances.map(\.directory), ["", ""])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Data").path))
    }

    func testMemcachedRejectsCacheErrorsAndConflictsWithOtherServices() throws {
        let redis = Workspace().make(.redis, root: root)
        let workspace = Workspace(instances: [redis])
        var cache = workspace.make(.memcached, root: root)
        cache.cacheMB = 0
        XCTAssertThrowsError(try workspace.replacing(cache).validate())
        cache.cacheMB = 32
        XCTAssertNoThrow(try workspace.replacing(cache).validate())
        cache.port = redis.port
        XCTAssertThrowsError(try workspace.replacing(cache).validate())
    }

    func testPathsAliasesAndPortCollisions() throws {
        let db = Workspace().make(.mysql, root: root)
        var w = Workspace(instances: [db])
        var other = w.make(.redis, root: root)
        let directory = other.directory
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        other.directory = db.directory.replacingOccurrences(of: root.path, with: alias.path) + "/nested"
        XCTAssertThrowsError(try w.replacing(other).validate())
        other.directory = directory
        other.port = db.port
        XCTAssertThrowsError(try w.replacing(other).validate())
        other.port = 443
        w.instances.append(other)
        var web = w.make(.nginx, root: root)
        web.tlsPort = 443
        XCTAssertThrowsError(try w.replacing(web).validate())
        web.tlsPort = 65536
        XCTAssertThrowsError(try w.replacing(web).validate())
        web.tlsPort = 8443
        web.formula = "php@8.3"
        XCTAssertThrowsError(try w.replacing(web).validate())
    }

    @MainActor
    func testRunnerStopsWhenSetupFails() async throws {
        let runner = Runner()
        let log = root.appendingPathComponent("log")
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        let item = Instance(engine: .php, name: "test", port: Int.random(in: 51000...60000))
        let plan = LaunchPlan(setup: [Command(URL(fileURLWithPath: "/usr/bin/false"), [])],
                              run: Command(URL(fileURLWithPath: "/bin/echo"), ["must-not-run"]))
        do {
            try await runner.start(item, plan: plan, log: log, brew: brew)
            XCTFail("Expected setup failure")
        } catch { XCTAssertTrue(error.localizedDescription.contains("false"), error.localizedDescription) }
        XCTAssertTrue(runner.active.isEmpty)
        XCTAssertFalse(Log.tail(log).contains("must-not-run"))
    }

    @MainActor
    func testTwoLoopbackProcessesAndConflict() async throws {
        let runner = Runner()
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        let port = Int.random(in: 51000...59000)
        let a = Instance(engine: .php, name: "a", port: port)
        let b = Instance(engine: .php, name: "b", port: port + 1)
        let command = """
        import socket,sys
        s = socket.socket()
        s.bind(('127.0.0.1', int(sys.argv[1])))
        s.listen()
        print('ready', flush=True)
        while True: s.accept()[0].close()
        """
        do {
            for item in [a,b] {
                let plan = LaunchPlan(run: Command(URL(fileURLWithPath: "/usr/bin/python3"), ["-c", command, String(item.port)]))
                try await runner.start(item, plan: plan, log: root.appendingPathComponent(item.name), brew: brew)
            }
            XCTAssertEqual(runner.active, Set([a.id,b.id]))
            XCTAssertThrowsError(try Loopback.check([port]))
            try await runner.stop(a)
            XCTAssertTrue(Loopback.available(b.port))
            XCTAssertEqual(runner.active, [b.id])
            try await runner.stop(b)
            XCTAssertTrue(runner.active.isEmpty)
            XCTAssertTrue(Log.tail(root.appendingPathComponent(a.name)).contains("ready"))
        } catch {
            try? await runner.stop(a)
            try? await runner.stop(b)
            throw error
        }
    }
}
