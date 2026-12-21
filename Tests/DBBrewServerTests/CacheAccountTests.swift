import XCTest
import BrewCore
@testable import DBBrewServer

final class CacheAccountTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("Cache Test \(UUID())")
    private func request(_ item: Instance, _ request: String) throws -> String {
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-w", "1", "127.0.0.1", String(item.port)]
        let input = Pipe(), output = Pipe()
        client.standardInput = input
        client.standardOutput = output
        client.standardError = FileHandle.nullDevice
        try client.run()
        try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        client.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func redis(_ item: Instance, _ args: String...) throws -> String {
        var query = "*\(args.count)\r\n"
        for part in args { query += "$\(part.utf8.count)\r\n\(part)\r\n" }
        return try request(item, query + "PING\r\nQUIT\r\n")
    }

    private func authenticate(_ item: Instance, name: String, password: String) throws -> Bool {
        let credentials = name + " " + password
        let reply = try request(item, "set auth 0 0 \(credentials.utf8.count)\r\n\(credentials)\r\nget sample\r\nquit\r\n")
        return reply.contains("STORED\r\nEND\r\n")
    }

    @MainActor
    private func exercise(_ engine: Engine, _ work: @MainActor (Store, Instance) async throws -> Void) async throws {
        guard Brew.detect()?.installed(engine.rawValue) != nil else { throw XCTSkip("Needs \(engine.title)") }
        let fm = FileManager.default
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        let store = Store(root: root)
        store.portState = .direct
        guard let port = (0..<100).lazy.map({ _ in Int.random(in: 20000...48000) }).first(where: {
            (try? Loopback.check([$0])) != nil
        }) else { throw Problem("No available local port") }
        let item = Instance(engine: engine, name: engine.title, port: port,
                            directory: engine.usesDataDirectory ? root.appendingPathComponent("data").path : "")
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        try store.save(Workspace(instances: [item]))
        do {
            try await work(store, item)
            try await store.shutdown()
        } catch {
            try await store.shutdown()
            throw error
        }
        XCTAssertTrue(store.runner.active.isEmpty)
    }

    @MainActor private func start(_ store: Store, _ item: Instance) async throws {
        store.start(item)
        while store.busy != nil { try await Task.sleep(nanoseconds: 30_000_000) }
        if let error = store.problem { throw Problem(error) }
        XCTAssertTrue(store.active.contains(item.id))
    }

    @MainActor
    func testRedisSwitchModesAcrossRestartAndReattach() async throws {
        try await exercise(.redis) { store, item in
            let profile = store.databaseProfile(item)
            let first = "Test 密码#\"\\ " + UUID().uuidString
            let second = UUID().uuidString
            let named = DatabaseLogin(mode: .account, username: "test-admin")
            let only = DatabaseLogin(mode: .password, username: "")
            try await store.saveDatabaseLogin(named, replacing: profile.login(), password: first, for: item)
            XCTAssertTrue(store.runner.active.isEmpty)
            try await start(store, item)
            XCTAssertTrue(try redis(item, "PING").contains("NOAUTH"))
            XCTAssertTrue(try redis(item, "AUTH", first).contains("WRONGPASS"))
            XCTAssertTrue(try redis(item, "AUTH", named.username, first).contains("+OK\r\n+PONG"))
            try await store.saveDatabaseLogin(named, replacing: named, password: second, for: item)
            XCTAssertTrue(try redis(item, "AUTH", named.username, first).contains("WRONGPASS"))
            XCTAssertTrue(try redis(item, "AUTH", named.username, second).contains("+OK\r\n+PONG"))
            try await store.saveDatabaseLogin(only, replacing: named, password: first, for: item)
            XCTAssertTrue(try redis(item, "AUTH", first).contains("+OK\r\n+PONG"))
            XCTAssertTrue(try redis(item, "AUTH", named.username, second).contains("WRONGPASS"))
            try await store.shutdown()
            let new = Instance(engine: .redis, name: "Reattached", port: item.port, directory: item.directory)
            try store.save(Workspace(instances: [new]))
            try await start(store, new)
            XCTAssertEqual(try store.databaseProfile(new).login(), only)
            XCTAssertTrue(try redis(new, "AUTH", first).contains("+OK\r\n+PONG"))
            for path in [profile.runtime.appendingPathComponent("users.acl"), store.log(item),
                         root.appendingPathComponent("workspace.json"),
                         URL(fileURLWithPath: item.directory).appendingPathComponent(".db-brew-database.json")] {
                let bytes = try Data(contentsOf: path)
                for value in [first, second] { XCTAssertNil(bytes.range(of: Data(value.utf8))) }
            }
            try await store.saveDatabaseLogin(.initial(.redis), replacing: only, password: "", for: new)
            XCTAssertTrue(try redis(new, "PING").contains("+PONG"))
            let acl = store.databaseProfile(new).runtime.appendingPathComponent("users.acl")
            XCTAssertEqual(try Data(contentsOf: acl), Data())
        }
    }

    @MainActor
    func testMemcachedLoginRotationAndRemoval() async throws {
        try await exercise(.memcached) { store, item in
            let profile = store.databaseProfile(item)
            XCTAssertNil(profile.config)
            let old = UUID().uuidString, new = UUID().uuidString
            let a = DatabaseLogin(mode: .account, username: "alpha")
            let b = DatabaseLogin(mode: .account, username: "beta")
            try await store.saveDatabaseLogin(a, replacing: profile.login(), password: old, for: item)
            try await start(store, item)
            XCTAssertFalse(try request(item, "get sample\r\nquit\r\n").contains("END"))
            XCTAssertTrue(try authenticate(item, name: "alpha", password: old))
            try await store.saveDatabaseLogin(b, replacing: a, password: new, for: item)
            XCTAssertFalse(try authenticate(item, name: "alpha", password: old))
            XCTAssertTrue(try authenticate(item, name: "beta", password: new))
            XCTAssertEqual(try profile.login(), b)
            let file = profile.runtime.appendingPathComponent("memcached.auth")
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            for url in [root.appendingPathComponent("workspace.json"), store.log(item)] {
                let bytes = try Data(contentsOf: url)
                for value in [old, new] { XCTAssertNil(bytes.range(of: Data(value.utf8))) }
            }
            try await store.saveDatabaseLogin(.initial(.memcached), replacing: b, password: "", for: item)
            XCTAssertTrue(try request(item, "get sample\r\nquit\r\n").contains("END"))
            XCTAssertEqual(try Data(contentsOf: file).count, 0)
        }
    }
}
