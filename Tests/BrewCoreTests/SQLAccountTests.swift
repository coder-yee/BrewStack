import Foundation
import XCTest
@testable import BrewCore

final class SQLAccountTests: XCTestCase {
    func testRejectsInvalidNamesAndSecretsBeforeMaintenance() {
        for kind in [DatabaseKind.mysql, .mariadb, .postgresql] {
            for name in ["", "-wrong", "user@localhost", "bad'name", "bad\nname", String(repeating: "a", count: 33)] {
                XCTAssertThrowsError(try SQLAccount.validate(kind: kind, currentUser: "root", username: name, password: "x"))
                XCTAssertThrowsError(try SQLAccount.validate(kind: kind, currentUser: name, username: "dbuser", password: "x"))
            }
            for secret in ["", "x\nx", "\0", String(repeating: "密", count: 43)] {
                XCTAssertThrowsError(try SQLAccount.validate(kind: kind, currentUser: "root", username: "dbuser", password: secret))
            }
        }
        for name in ["pg_reserved", "public", "none"] {
            XCTAssertThrowsError(try SQLAccount.validate(kind: .postgresql, currentUser: "postgres", username: name, password: "x"))
        }
    }

    func testUnmarkedAndPartiallyInitializedStoresCannotBeModified() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = root.appendingPathComponent("store")
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let server = Command(URL(fileURLWithPath: "/unavailable/bin/mysqld"), ["--datadir=" + store.path])
        for i in 0...1 {
            if i == 1 {
                let marker = #"{"format":1,"kind":"mysql","id":"\#(UUID())","version":"8.4"}"#
                try Data(marker.utf8).write(to: root.appendingPathComponent(".db-brew-database.json"))
            }
            do {
                try await SQLAccount.change(kind: .mysql, plan: LaunchPlan(run: server), currentUser: "root",
                                            username: "admin", password: "test", runtime: root)
                XCTFail("Unmanaged store accepted")
            } catch {
                XCTAssertTrue(error is Problem)
            }
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: store.path).isEmpty)
        }
    }

    @MainActor
    func testMySQLAccountAndPasswordReset() async throws { try await exercise(.mysql) }

    @MainActor
    func testMariaDBAccountAndPasswordReset() async throws { try await exercise(.mariadb) }

    @MainActor
    func testPostgresAccountAndPasswordReset() async throws { try await exercise(.postgresql) }

    /// Only disposable local data and high loopback ports. Client login
    /// failures are tested only against our own fresh administrator records.
    @MainActor
    private func exercise(_ kind: DatabaseKind) async throws {
        guard let brew = Brew.detect(), let prefix = brew.installed(kind.rawValue) else {
            throw XCTSkip("Requires local \(kind.rawValue)")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("DB Brew SQL \(UUID())")
        let data = root.appendingPathComponent("测试数据库")
        let runtime = root.appendingPathComponent("run")
        let log = runtime.appendingPathComponent("service.log")
        let port = try XCTUnwrap((0..<128).lazy.map { _ in Int.random(in: 20_000...48_000) }
            .first(where: { (try? Loopback.check([$0])) != nil }))
        let item = Instance(engine: try XCTUnwrap(Engine(rawValue: kind.rawValue)), name: "Local test", port: port)
        let runner = Runner()
        let pg = kind == .postgresql
        let old = pg ? "postgres" : "root"
        let changed = "dev_1"
        let token = UUID().uuidString
        let secret = "密#'\\\"\\n;! " + UUID().uuidString
        let reset = UUID().uuidString
        let record = "CREATE TABLE sample(value varchar(64));INSERT INTO sample VALUES ('\(token)');"
        let create = (pg ? "" : "CREATE DATABASE dbbrew_check; USE dbbrew_check;") + record
        let query = "SELECT value FROM " + (pg ? "" : "dbbrew_check.") + "sample;"
        let plan = try Database.prepare(kind: kind, prefix: prefix, data: data, runtime: runtime, port: port)
        defer { if runner.active.isEmpty { try? fm.removeItem(at: root) } }
        let client = prefix.appendingPathComponent(pg ? "bin/psql" : kind == .mysql ? "bin/mysql" : "bin/mariadb")
        guard fm.isExecutableFile(atPath: client.path) else { throw XCTSkip("Missing \(client.lastPathComponent)") }

        func login(_ name: String, _ password: String, _ sql: String) throws -> String? {
            let p = Process(), output = Pipe()
            p.executableURL = client
            p.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C",
                             pg ? "PGPASSWORD" : "MYSQL_PWD": password]
            p.arguments = pg
                ? ["-X", "-w", "-qAt", "-h", "127.0.0.1", "-p", String(port), "-U", name,
                   "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", sql]
                : ["--no-defaults", "--host=127.0.0.1", "--protocol=TCP", "--port=\(port)",
                   "--user=\(name)", "--batch", "--skip-column-names", "--connect-timeout=5", "--execute", sql]
            p.standardOutput = output
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            try p.run()
            let result = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            try await runner.start(item, plan: plan, log: log, brew: brew)
            XCTAssertNotNil(try login(old, "", create))
            try await runner.stop(item)
            var args = plan.run.arguments
            if pg {
                let hba = root.appendingPathComponent("pg_hba.conf")
                try Data("host all all 127.0.0.1/32 scram-sha-256\n".utf8).write(to: hba)
                args += ["-c", "hba_file=" + hba.path]
            }
            let launch = LaunchPlan(run: Command(plan.run.executable, args))
            try await SQLAccount.change(kind: kind, plan: launch, currentUser: old,
                                        username: changed, password: secret, runtime: runtime)
            try await runner.start(item, plan: launch, log: log, brew: brew)
            XCTAssertEqual(try login(changed, secret, query), token)
            XCTAssertNil(try login(old, "", "SELECT 1;"))
            XCTAssertNil(try login(changed, "", "SELECT 1;"))
            if !pg {
                XCTAssertEqual(try login(changed, secret, "SELECT COUNT(*) FROM mysql.user WHERE User='root';"), "0")
            }
            // An existing destination must prevent both password change and rename.
            let reserve = pg ? "CREATE ROLE occupied NOLOGIN;" : "CREATE USER 'occupied'@'localhost' ACCOUNT LOCK;"
            XCTAssertNotNil(try login(changed, secret, reserve))
            try await runner.stop(item)
            do {
                try await SQLAccount.change(kind: kind, plan: launch, currentUser: changed,
                                            username: "occupied", password: reset, runtime: runtime)
                XCTFail("Renamed administrator over another user")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains(reset))
            }
            try await runner.start(item, plan: launch, log: log, brew: brew)
            XCTAssertEqual(try login(changed, secret, query), token)
            try await runner.stop(item)
            try await SQLAccount.change(kind: kind, plan: launch, currentUser: changed,
                                        username: changed, password: reset, runtime: runtime)
            try await runner.start(item, plan: launch, log: log, brew: brew)
            XCTAssertNil(try login(changed, secret, "SELECT 1;"))
            XCTAssertEqual(try login(changed, reset, query), token)
            try await runner.stop(item)
            let logs = Log.tail(log)
            XCTAssertFalse(logs.contains(secret))
            XCTAssertFalse(logs.contains(reset))
        } catch {
            try? await runner.stop(item)
            throw error
        }
    }
}
