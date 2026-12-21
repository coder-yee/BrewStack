import Foundation
import XCTest
import BrewCore
@testable import DBBrewServer

final class DatabaseEditorIntegrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("DB Brew Config \(UUID())", isDirectory: true)

    private func freePort() throws -> Int {
        for _ in 0..<100 {
            let port = Int.random(in: 20_000...48_000)
            if (try? Loopback.check([port])) != nil { return port }
        }
        throw Problem("No free loopback test port")
    }

    private func redis(_ cli: URL, port: Int, password: String? = nil, args: [String]) throws -> String {
        let process = Process()
        process.executableURL = cli
        process.arguments = ["-h", "127.0.0.1", "-p", String(port), "--raw"] + args
        var environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        environment["REDISCLI_AUTH"] = password
        process.environment = environment
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    func testRedisConfigPreservesLoginDataAndRunningStateIncludingRollback() async throws {
        let fm = FileManager.default
        guard let prefix = Brew.detect()?.installed("redis"),
              fm.isExecutableFile(atPath: prefix.appendingPathComponent("bin/redis-cli").path) else {
            throw XCTSkip("Requires an installed Homebrew Redis with redis-cli")
        }
        let cli = prefix.appendingPathComponent("bin/redis-cli")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let originalLanguage: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { originalLanguage.apply() }
        let store = Store(root: root)
        store.portState = .direct
        store.hostsWriter = { _ in XCTFail("Database-only test must not change hosts") }
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        let item = Instance(engine: .redis, name: "Config test", port: try freePort(),
                            directory: root.appendingPathComponent("data").path)
        try store.save(Workspace(instances: [item]))
        let profile = store.databaseProfile(item)
        let config = try XCTUnwrap(profile.config)
        let original = try config.load()
        let idle = "timeout 11\n"
        try await store.saveDatabaseConfiguration(idle, replacing: original, for: item)
        XCTAssertEqual(try config.load(), idle)
        XCTAssertTrue(store.runner.active.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: item.directory))

        let password = UUID().uuidString
        let login = DatabaseLogin(mode: .password, username: "")
        try await store.saveDatabaseLogin(login, replacing: profile.login(), password: password, for: item)
        XCTAssertTrue(store.runner.active.isEmpty)
        do {
            store.start(item)
            while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
            if let problem = store.problem { throw Problem(problem) }
            let get = ["CONFIG", "GET", "timeout"]
            XCTAssertEqual(try redis(cli, port: item.port, password: password, args: get), "timeout\n11")
            XCTAssertEqual(try redis(cli, port: item.port, password: password, args: ["SET", "dbbrew", "kept"]), "OK")
            let live = "timeout 23\nmaxmemory-policy noeviction\n"
            try await store.saveDatabaseConfiguration(live, replacing: idle, for: item)
            XCTAssertEqual(try redis(cli, port: item.port, password: password, args: get), "timeout\n23")

            // A malformed policy passes lexical validation but the real engine
            // refuses it. Verify rollback after the process has actually stopped.
            let rejected = "timeout 42\nmaxmemory-policy dbbrew_invalid_policy\n"
            XCTAssertNoThrow(try config.validate(rejected))
            for (candidate, old) in [(live + "port 50001\n", live), (live + "requirepass changed\n", live),
                                     (live + "user default on nopass\n", live), ("timeout 42\n", idle), (rejected, live)] {
                do {
                    try await store.saveDatabaseConfiguration(candidate, replacing: old, for: item)
                    XCTFail("Expected configuration to be rejected")
                } catch { XCTAssertFalse(error.localizedDescription.contains(password)) }
                XCTAssertEqual(try config.load(), live)
                XCTAssertEqual(try profile.login(), login)
                XCTAssertTrue(store.active.contains(item.id))
                XCTAssertTrue(try redis(cli, port: item.port, args: ["PING"]).contains("NOAUTH"))
                XCTAssertEqual(try redis(cli, port: item.port, password: password, args: get), "timeout\n23")
                XCTAssertEqual(try redis(cli, port: item.port, password: password, args: ["GET", "dbbrew"]), "kept")
            }
            try await store.shutdown()
        } catch {
            try await Task { @MainActor in
                while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
                try await store.shutdown()
            }.value
            throw error
        }
        XCTAssertTrue(store.runner.active.isEmpty)
        XCTAssertEqual(try config.load(), "timeout 23\nmaxmemory-policy noeviction\n")
    }
}
