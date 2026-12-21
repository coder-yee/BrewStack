import BrewCore
import Foundation
import XCTest
@testable import DBBrewServer

/// Exercise the same Store methods as the account sheet, without ever
/// attaching the user's workspace, port helper or existing data.
final class SQLStoreTests: XCTestCase {
    @MainActor
    func testPostgreSQLProvisionResetAndReattach() async throws { try await exercise(.postgresql) }

    @MainActor
    func testMySQLProvisionResetAndReattach() async throws { try await exercise(.mysql) }

    @MainActor
    func testMariaDBProvisionResetAndReattach() async throws { try await exercise(.mariadb) }

    @MainActor
    private func open(_ root: URL) -> Store {
        let store = Store(root: root)
        store.hostsWriter = { _ in XCTFail("A database operation must not change hosts") }
        store.portState = .direct
        return store
    }

    @MainActor
    private func start(_ item: Instance, in store: Store) async throws {
        store.start(item)
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        if let problem = store.problem { throw Problem(problem) }
        guard store.active.contains(item.id) else { throw Problem("Local SQL server did not start") }
    }

    private func port() throws -> Int {
        for _ in 0..<128 {
            let value = Int.random(in: 20_000...48_000)
            if (try? Loopback.check([value])) != nil { return value }
        }
        throw Problem("No free loopback port")
    }

    @MainActor
    private func exercise(_ engine: Engine) async throws {
        let fm = FileManager.default
        guard let prefix = Brew.detect()?.installed(engine.rawValue) else { throw XCTSkip("No Homebrew SQL server") }
        let postgres = engine == .postgresql
        let client = prefix.appendingPathComponent(postgres ? "bin/psql" : engine == .mariadb ? "bin/mariadb" : "bin/mysql")
        guard fm.isExecutableFile(atPath: client.path) else { throw XCTSkip("Missing SQL client") }
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("DB Brew store \(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let data = root.appendingPathComponent("项目 data")
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        var store = open(root)
        defer {
            language.apply()
            if store.runner.active.isEmpty { try? fm.removeItem(at: root) }
        }
        let item = Instance(engine: engine, name: "Development", port: try port(), directory: data.path)
        let initial = DatabaseLogin.initial(engine)
        let admin = DatabaseLogin(mode: .account, username: "sql-dev")
        let first = UUID().uuidString, second = UUID().uuidString
        let token = UUID().uuidString
        let create = (postgres ? "" : "CREATE DATABASE sqltest; USE sqltest;") +
            "CREATE TABLE proof(value varchar(64)); INSERT INTO proof VALUES ('\(token)');"
        let read = "SELECT value FROM " + (postgres ? "" : "sqltest.") + "proof;"

        func query(_ item: Instance, user: String, password: String, sql: String) throws -> String? {
            let process = Process(), output = Pipe()
            process.executableURL = client
            process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C",
                                   postgres ? "PGPASSWORD" : "MYSQL_PWD": password]
            process.arguments = postgres
                ? ["-X", "-w", "-qAt", "-h", "127.0.0.1", "-p", String(item.port), "-U", user,
                   "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c", sql]
                : ["--no-defaults", "--host=127.0.0.1", "--protocol=TCP", "--port=\(item.port)",
                   "--user=\(user)", "--batch", "--skip-column-names", "--connect-timeout=5", "--execute", sql]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            try store.save(Workspace(instances: [item]))
            XCTAssertFalse(fm.fileExists(atPath: data.path))
            XCTAssertEqual(try store.databaseProfile(item).login(), initial)
            try await store.saveDatabaseLogin(admin, replacing: initial, password: first, for: item)
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertTrue(store.active.isEmpty)
            XCTAssertFalse(Loopback.available(item.port))
            XCTAssertEqual(try store.databaseProfile(item).login(), admin)
            try await start(item, in: store)
            XCTAssertNil(try query(item, user: initial.username, password: "", sql: "SELECT 1;"))
            XCTAssertNil(try query(item, user: admin.username, password: "", sql: "SELECT 1;"))
            XCTAssertNotNil(try query(item, user: admin.username, password: first, sql: create))
            try await store.saveDatabaseLogin(admin, replacing: admin, password: second, for: item)
            XCTAssertTrue(store.active.contains(item.id))
            XCTAssertEqual(try query(item, user: admin.username, password: second, sql: read), token)
            XCTAssertNil(try query(item, user: admin.username, password: first, sql: "SELECT 1;"))
            try await store.shutdown()

            store = open(root)
            XCTAssertEqual(store.workspace.services, [item])
            XCTAssertEqual(try store.databaseProfile(item).login(), admin)
            let attached = Instance(engine: engine, name: "Reattached", port: try port(), directory: data.path)
            try store.save(Workspace(instances: [attached]))
            XCTAssertNotEqual(item.id, attached.id)
            XCTAssertEqual(try store.databaseProfile(attached).login(), admin)
            try await start(attached, in: store)
            XCTAssertEqual(try query(attached, user: admin.username, password: second, sql: read), token)
            XCTAssertNil(try query(attached, user: admin.username, password: "", sql: "SELECT 1;"))
            XCTAssertNil(try query(attached, user: admin.username, password: first, sql: "SELECT 1;"))
            try await store.shutdown()
            for path in [root.appendingPathComponent("workspace.json"), data.appendingPathComponent(".db-brew-database.json"),
                         store.log(item), store.log(attached)] {
                let bytes = try Data(contentsOf: path)
                XCTAssertNil(bytes.range(of: Data(first.utf8)))
                XCTAssertNil(bytes.range(of: Data(second.utf8)))
            }
        } catch {
            try? await store.shutdown()
            throw error
        }
    }
}
