import Foundation
import XCTest
import BrewCore

final class DatabaseTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var keg: URL { root.appendingPathComponent("brew") }
    private var data: URL { root.appendingPathComponent("本地 数据/项目 A") }
    private var store: URL { data.appendingPathComponent("store") }
    private var runtime: URL { root.appendingPathComponent("runtime") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/dbbrew-tests-\(UUID())", isDirectory: true)
        try install(at: keg)
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    // Executable placeholders only. No server or Homebrew process runs in these tests.
    private func install(at prefix: URL) throws {
        let bin = prefix.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["mysqld", "mariadbd", "mariadb-install-db", "initdb", "postgres", "redis-server", "mongod", "memcached"] {
            let file = bin.appendingPathComponent(name)
            try Data().write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
    }

    private func prepare(_ kind: DatabaseKind, at path: URL? = nil, work: URL? = nil,
                         prefix: URL? = nil, port: Int = 3456, formula: String = "") throws -> LaunchPlan {
        try Database.prepare(kind: kind, prefix: prefix ?? keg, data: path ?? data,
                             runtime: work ?? runtime, port: port, formula: formula)
    }

    func testAccountProtectedFolderCannotStartUsingAnUnawareLauncher() throws {
        let item = Instance(engine: .redis, name: "cache", port: 3456, directory: data.path)
        let profile = DatabaseProfile(item: item, runtime: runtime)
        _ = try prepare(.redis, formula: item.formula)
        XCTAssertEqual(try profile.login(), .initial(.redis))
        let only = DatabaseLogin(mode: .password, username: "")
        _ = try profile.record(only, password: UUID().uuidString, prefix: keg, expecting: .initial(.redis))
        XCTAssertThrowsError(try prepare(.redis, formula: item.formula))
        XCTAssertTrue(try profile.prepare(prefix: keg).run.arguments.contains("--aclfile"))
        let marker = data.appendingPathComponent(".db-brew-database.json")
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any])
        XCTAssertEqual(stored["format"] as? Int, 2)
        stored["login"] = nil
        try JSONSerialization.data(withJSONObject: stored).write(to: marker)
        XCTAssertThrowsError(try profile.prepare(prefix: keg))
    }

    func testLegacyRedisRequiresMatchingPasswordFileAndRejectsNamedAccounts() throws {
        let redis = root.appendingPathComponent("5.0.14")
        try install(at: redis)
        let item = Instance(engine: .redis, name: "legacy", port: 3456, directory: data.path)
        let profile = DatabaseProfile(item: item, runtime: runtime)
        _ = try profile.prepare(prefix: redis)
        let name = DatabaseLogin(mode: .account, username: "admin")
        let only = DatabaseLogin(mode: .password, username: "")
        XCTAssertThrowsError(try profile.record(name, password: "abc", prefix: redis, expecting: .initial(.redis)))
        _ = try profile.record(only, password: "Test 密码#\"\\ ", prefix: redis, expecting: .initial(.redis))
        let file = data.appendingPathComponent(".db-brew-redis-password.conf")
        let args = try profile.prepare(prefix: redis).run.arguments
        XCTAssertEqual(Array(args.suffix(2)), ["--include", file.path])
        let original = try Data(contentsOf: file)
        for invalid in ["", "requirepass \"\\x31\"\n", "requirepass \"\\xaa\"\nbind 0.0.0.0\n"] {
            try Data(invalid.utf8).write(to: file)
            XCTAssertThrowsError(try profile.prepare(prefix: redis))
        }
        try original.write(to: file)
        _ = try profile.record(.initial(.redis), password: "", prefix: redis, expecting: only)
        XCTAssertFalse(try profile.prepare(prefix: redis).run.arguments.contains("--include"))
        XCTAssertEqual(try Data(contentsOf: file), Data())
    }

    func testMemcachedRunsInForegroundWithLoopbackTCPOnly() throws {
        let before = try fm.subpathsOfDirectory(atPath: root.path).sorted()
        let plan = try Memcached.prepare(prefix: keg, port: 11213, cacheMB: 128)
        XCTAssertTrue(plan.setup.isEmpty)
        XCTAssertEqual(plan.run.executable.path, keg.appendingPathComponent("bin/memcached").path)
        XCTAssertEqual(plan.run.arguments, ["-l", "127.0.0.1", "-p", "11213", "-U", "0", "-m", "128"])
        XCTAssertFalse(plan.run.arguments.contains("-d"))
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testMemcachedRejectsInvalidLimitsPortsAndMissingBinary() throws {
        for limit in [-1, 0, Int(Int32.max) + 1] {
            XCTAssertThrowsError(try Memcached.prepare(prefix: keg, port: 11211, cacheMB: limit))
        }
        for port in [0, 65536] {
            XCTAssertThrowsError(try Memcached.prepare(prefix: keg, port: port, cacheMB: 64))
        }
        XCTAssertThrowsError(try Memcached.prepare(prefix: root, port: 11211, cacheMB: 64))
    }

    func testMySQLUsesOnlyItsOwnPathsAndDisablesXProtocol() throws {
        let plan = try prepare(.mysql)
        XCTAssertEqual(plan.setup.first?.arguments.first, "--no-defaults")
        XCTAssertTrue(plan.setup[0].arguments.contains("--initialize-insecure"))
        XCTAssertEqual(plan.run.executable.lastPathComponent, "mysqld")
        XCTAssertEqual(plan.run.arguments.first, "--no-defaults")
        for flag in ["--bind-address=127.0.0.1", "--port=3456", "--mysqlx=0", "--datadir=\(store.path)"] {
            XCTAssertTrue(plan.run.arguments.contains(flag))
        }
        XCTAssertFalse(plan.run.arguments.contains("--initialize-insecure"))
        XCTAssertEqual(plan.setup.last?.executable.path, "/usr/bin/touch")
        try fm.createDirectory(at: store.appendingPathComponent("mysql"), withIntermediateDirectories: false)
        try Data().write(to: URL(fileURLWithPath: try XCTUnwrap(plan.setup.last?.arguments.first)))
        let restarted = try prepare(.mysql, port: 3457)
        XCTAssertTrue(restarted.setup.isEmpty)
        XCTAssertTrue(restarted.run.arguments.contains("--port=3457"))
        XCTAssertThrowsError(try prepare(.mariadb))
    }

    func testMariaDBAndLongRuntimeUseSeparateShortSockets() throws {
        let deep = runtime.appendingPathComponent(String(repeating: "中文", count: 20))
        let first = try prepare(.mariadb, work: deep)
        XCTAssertEqual(first.setup[0].executable.lastPathComponent, "mariadb-install-db")
        XCTAssertEqual(first.setup[0].arguments.first, "--no-defaults")
        XCTAssertTrue(first.setup[0].arguments.contains("--auth-root-authentication-method=normal"))
        XCTAssertEqual(first.run.executable.lastPathComponent, "mariadbd")
        XCTAssertTrue(first.run.arguments.contains("--bind-address=127.0.0.1"))
        XCTAssertFalse(first.run.arguments.contains("--mysqlx=0"))
        let other = try prepare(.mariadb, at: root.appendingPathComponent("other"),
                                work: deep.appendingPathComponent("second"), port: 3457)
        func socket(_ plan: LaunchPlan) throws -> String {
            let path = try XCTUnwrap(plan.run.arguments.first { $0.hasPrefix("--socket=") })
            return String(path.dropFirst("--socket=".count))
        }
        XCTAssertLessThan(try socket(first).utf8.count, 104)
        XCTAssertNotEqual(try socket(first), try socket(other))
        XCTAssertEqual(try socket(first), try socket(prepare(.mariadb, work: deep)))
    }

    func testInterruptedPostgresInitDoesNotOverwriteAnyData() throws {
        let plan = try prepare(.postgresql)
        XCTAssertEqual(plan.setup.first?.executable.lastPathComponent, "initdb")
        XCTAssertTrue(plan.setup[0].arguments.contains("--username=postgres"))
        XCTAssertTrue(plan.setup[0].arguments.contains("--auth=trust"))
        XCTAssertTrue(plan.run.arguments.contains(store.path))
        XCTAssertTrue(plan.run.arguments.contains("127.0.0.1"))
        XCTAssertTrue(plan.run.arguments.contains("unix_socket_directories="))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.path).isEmpty)
        XCTAssertFalse(try prepare(.postgresql).setup.isEmpty)
        let partial = store.appendingPathComponent("PG_VERSION")
        try Data("17".utf8).write(to: partial)
        XCTAssertThrowsError(try prepare(.postgresql))
        XCTAssertEqual(try String(contentsOf: partial), "17")
        XCTAssertFalse(try prepare(.postgresql, at: root.appendingPathComponent("新目录")).setup.isEmpty)
        XCTAssertEqual(try String(contentsOf: partial), "17")
    }

    func testRedisAndMongoUseForegroundLoopbackWithIndependentStores() throws {
        for kind in [DatabaseKind.redis, .mongodb] {
            let path = data.appendingPathComponent(kind.rawValue)
            let plan = try prepare(kind, at: path)
            XCTAssertTrue(plan.setup.isEmpty)
            XCTAssertTrue(plan.run.arguments.contains("127.0.0.1"))
            XCTAssertTrue(plan.run.arguments.contains("3456"))
            XCTAssertTrue(plan.run.arguments.contains(path.appendingPathComponent("store").path))
            XCTAssertFalse(plan.run.arguments.contains("--fork"))
            XCTAssertTrue(plan.run.arguments.contains(kind == .redis ? "--protected-mode" : "--nounixsocket"))
            XCTAssertTrue(try prepare(kind, at: path).setup.isEmpty)
        }
    }

    func testKegVersionAndFallbackFormulaGuardStorageFormat() throws {
        for version in ["8.4.1", "8.4.3_2", "9.0.1"] {
            try install(at: root.appendingPathComponent(version))
        }
        _ = try prepare(.mysql, prefix: root.appendingPathComponent("8.4.1"), formula: "mysql")
        XCTAssertNoThrow(try prepare(.mysql, prefix: root.appendingPathComponent("8.4.3_2"), formula: "mysql@8.4"))
        XCTAssertThrowsError(try prepare(.mysql, prefix: root.appendingPathComponent("9.0.1"), formula: "mysql"))
        let pg = root.appendingPathComponent("postgres")
        _ = try prepare(.postgresql, at: pg, formula: "postgresql@17")
        XCTAssertThrowsError(try prepare(.postgresql, at: pg, formula: "postgresql@18"))
    }

    func testRejectUnmanagedDataSymlinksAndOverlaps() throws {
        try fm.createDirectory(at: data, withIntermediateDirectories: true)
        let original = data.appendingPathComponent("mysql")
        try Data("keep".utf8).write(to: original)
        XCTAssertThrowsError(try prepare(.mysql))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: data.path), ["mysql"])
        XCTAssertEqual(try String(contentsOf: original), "keep")
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: data)
        XCTAssertThrowsError(try prepare(.redis, at: link))
        XCTAssertThrowsError(try prepare(.redis, at: runtime))
        XCTAssertThrowsError(try prepare(.redis, at: runtime.appendingPathComponent("nested")))
        let alias = URL(fileURLWithPath: "/private\(keg.path)/nested")
        XCTAssertThrowsError(try prepare(.redis, at: alias))
        XCTAssertThrowsError(try prepare(.redis, at: URL(fileURLWithPath: "/")))
        let clean = root.appendingPathComponent("clean")
        _ = try prepare(.redis, at: clean)
        XCTAssertThrowsError(try prepare(.mongodb, at: clean.appendingPathComponent("store/other")))
        let db = clean.appendingPathComponent("store")
        try fm.removeItem(at: db)
        try fm.createSymbolicLink(at: db, withDestinationURL: data)
        XCTAssertThrowsError(try prepare(.redis, at: clean))
    }

    func testInvalidPortAndMissingBinariesNeverClaimDirectory() throws {
        for port in [0, -1, 65536] {
            XCTAssertThrowsError(try prepare(.mysql, port: port))
        }
        XCTAssertThrowsError(try prepare(.mysql, prefix: root.appendingPathComponent("missing")))
        XCTAssertFalse(fm.fileExists(atPath: data.path))
    }
}
