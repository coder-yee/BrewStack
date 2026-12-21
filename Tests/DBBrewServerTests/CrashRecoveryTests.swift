import Darwin
import Foundation
import XCTest
@testable import BrewCore
@testable import DBBrewServer

/// Only the child XCTest process dies. The parent owns a second, unrelated
/// cache and checks that neither its port nor its in-memory value is lost.
final class CrashRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private let childKey = "DBBREW_TEST_CRASH_CHILD"
    private struct Ready: Codable {
        let pid: pid_t
        let nonce: UUID
        let fpmPort: Int
    }

    private func directory(_ nonce: UUID) -> URL {
        fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("dbbrew-recovery-\(nonce.uuidString)", isDirectory: true)
    }

    @MainActor private func open(_ root: URL) -> Store {
        let store = Store(root: root)
        store.portState = .direct
        store.hostsWriter = { _ in throw Problem("Unexpected hosts request in crash test") }
        return store
    }

    private func command(_ executable: URL, _ args: [String], home: URL, input: String? = nil) throws -> String {
        let process = Process(), writer = Pipe(), reader = Pipe()
        process.executableURL = executable
        process.arguments = args
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "PGCONNECT_TIMEOUT": "4"]
        process.standardOutput = reader
        process.standardError = FileHandle.nullDevice
        process.standardInput = writer
        try process.run()
        if let input { try writer.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        try writer.fileHandleForWriting.close()
        let bytes = reader.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Problem("\(executable.lastPathComponent) failed") }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func exchange(_ item: Instance, _ text: String, root: URL) throws -> String {
        try command(URL(fileURLWithPath: "/usr/bin/nc"), ["-w", "3", "127.0.0.1", String(item.port)],
                    home: root, input: text + "\r\n")
    }

    private func checkFolder(_ path: String, for item: Instance) throws {
        let actual = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let expected = URL(fileURLWithPath: item.directory).appendingPathComponent("store").resolvingSymlinksInPath()
        guard actual.path == expected.path else { throw Problem("Refusing to write outside test store") }
    }

    private func verify(_ item: Instance, brew: Brew, nonce: UUID, writing: Bool) throws {
        let token = nonce.uuidString, root = directory(nonce)
        guard let prefix = brew.installed(item.formula) else { throw Problem("Missing test keg") }
        var ok = false
        switch item.engine {
        case .nginx:
            let page = try command(URL(fileURLWithPath: "/usr/bin/curl"),
                                   ["-q", "--noproxy", "*", "--silent", "--fail", "--max-time", "5",
                                    "--header", "Host: recover.test", "http://127.0.0.1:\(item.port)/"], home: root)
            ok = page == token + "|fpm-fcgi"
        case .memcached:
            let write = writing ? "set probe 0 0 \(token.count)\r\n\(token)\r\n" : ""
            let reply = try exchange(item, write + "get probe\r\nquit", root: root)
            // This cache is intentionally volatile, unlike Redis and the SQL stores.
            ok = writing ? reply.contains(token) : reply == "END"
        case .redis:
            let folder = try exchange(item, "CONFIG GET dir\r\nQUIT", root: root).components(separatedBy: "\r\n")
            guard folder.count >= 5 else { throw Problem("Redis did not report its store") }
            try checkFolder(folder[4], for: item)
            // No explicit SAVE: a persisted token proves the server had time to shut down.
            let write = writing ? "SET probe \(token)\r\n" : ""
            ok = try exchange(item, write + "GET probe\r\nQUIT", root: root).contains(token)
        case .mongodb:
            typealias B = MongoBSON
            let db = try MongoAdminConnection(port: item.port)
            let config = try db.command(B.number("getCmdLineOpts"))
            guard case .object(let parsed) = config["parsed"], case .object(let storage) = parsed["storage"],
                  case .text(let folder) = storage["dbPath"] else { throw Problem("MongoDB did not report its store") }
            try checkFolder(folder, for: item)
            let record = B.string("_id", token)
            if writing {
                try db.command(B.string("insert", "dbbrew_recovery") + B.array("documents", B.object("0", record)))
            }
            let reply = try db.command(B.string("find", "dbbrew_recovery") + B.object("filter", record))
            if case .object(let cursor) = reply["cursor"], case .object(let batch) = cursor["firstBatch"],
               case .object(let first) = batch["0"], case .text(let id) = first["_id"] {
                ok = id == token
            }
        case .mysql, .mariadb, .postgresql:
            let pg = item.engine == .postgresql
            let client = prefix.appendingPathComponent(pg ? "bin/psql" : item.engine == .mariadb ? "bin/mariadb" : "bin/mysql")
            let args = pg
                ? ["-X", "-w", "-qAt", "-h", "127.0.0.1", "-p", String(item.port), "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c"]
                : ["--no-defaults", "--protocol=TCP", "--host=127.0.0.1", "--port=\(item.port)", "--user=root", "--batch", "--skip-column-names", "--connect-timeout=4", "--execute"]
            func query(_ sql: String) throws -> String { try command(client, args + [sql], home: root) }
            try checkFolder(query(pg ? "SHOW data_directory;" : "SELECT @@datadir;"), for: item)
            if writing {
                let create = pg ? "" : "CREATE DATABASE recovery; USE recovery; "
                _ = try query(create + "CREATE TABLE probe(v varchar(64)); INSERT INTO probe VALUES ('\(token)');")
            }
            ok = try query(pg ? "SELECT v FROM probe;" : "SELECT v FROM recovery.probe;") == token
        case .php: break
        }
        guard ok else { throw Problem("Unexpected \(item.engine.title) reply during \(writing ? "initial write" : "recovery")") }
    }

    @MainActor private func child(_ nonce: UUID) async throws {
        let root = directory(nonce)
        guard try String(contentsOf: root.appendingPathComponent("owner")) == String(getppid()) else {
            throw Problem("Unexpected test parent")
        }
        let store = open(root)
        let brew = try XCTUnwrap(store.brew)
        let web = try XCTUnwrap(store.workspace.services.first { $0.engine == .nginx })
        do {
            for item in store.workspace.services {
                try await store.launch(item)
                try verify(item, brew: brew, nonce: nonce, writing: true)
            }
            let fpm = try XCTUnwrap(store.workers.ownedPorts(by: web.id).first)
            let ready = Ready(pid: getpid(), nonce: nonce, fpmPort: fpm)
            try JSONEncoder().encode(ready).write(to: root.appendingPathComponent("ready"), options: .atomic)
            // If the parent test fails before sending its signal, clean up normally.
            let deadline = ContinuousClock.now.advanced(by: .seconds(25))
            while ContinuousClock.now < deadline && getppid() != 1 && !fm.fileExists(atPath: root.appendingPathComponent("cancel").path) {
                // Exit without running defer, application delegates or Store.shutdown.
                if fm.fileExists(atPath: root.appendingPathComponent("exit-now").path) { _exit(73) }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw Problem("No simulated crash received")
        } catch {
            try await store.shutdown()
            throw error
        }
    }

    @MainActor
    func testForcedExitReleasesOwnedPortsAndRecoversData() async throws {
        try await exercise(immediate: false)
    }

    @MainActor
    func testRestartImmediatelyAfterAbnormalExit() async throws {
        try await exercise(immediate: true)
    }

    @MainActor
    private func exercise(immediate: Bool) async throws {
        if let raw = ProcessInfo.processInfo.environment[childKey] {
            return try await child(XCTUnwrap(UUID(uuidString: raw)))
        }
        guard let brew = Brew.detect(), ["nginx", "redis", "memcached"].allSatisfy({ brew.installed($0) != nil }) else {
            throw XCTSkip("Needs installed Nginx, Redis and Memcached")
        }
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        let nonce = UUID(), root = directory(nonce)
        let initial = open(root)
        guard let php = initial.installedPHP.first else { throw XCTSkip("Needs an installed PHP") }
        let project = root.appendingPathComponent("web")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        try Data("<?php echo '\(nonce.uuidString)|', PHP_SAPI;".utf8).write(to: project.appendingPathComponent("index.php"))
        var reserved = Set<Int>()
        func port() throws -> Int {
            for _ in 0..<120 {
                let value = Int.random(in: 20_000...48_000)
                if reserved.insert(value).inserted && (try? Loopback.check([value])) != nil { return value }
            }
            throw Problem("No free loopback port")
        }
        var web = Instance(engine: .nginx, name: "Recovery web", port: try port(), tlsPort: try port())
        web.sites = [Site(host: "recover.test", root: project.path, php: php.formula, indexFiles: "index.php")]
        var items = [web]
        for engine in [Engine.memcached, .mysql, .mariadb, .postgresql, .mongodb, .redis] where brew.installed(engine.rawValue) != nil {
            let data = engine.usesDataDirectory ? root.appendingPathComponent(engine.rawValue).path : ""
            items.append(Instance(engine: engine, name: engine.title, port: try port(), directory: data))
        }
        try initial.save(Workspace(instances: items))
        try String(getpid()).write(to: root.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
        let bystander = Instance(engine: .memcached, name: "Separate owner", port: try port())
        let witness = Runner()
        let cachePrefix = try XCTUnwrap(brew.installed("memcached"))
        let plan = try Memcached.prepare(prefix: cachePrefix, port: bystander.port, cacheMB: 8)
        let helper = Process()
        helper.executableURL = try XCTUnwrap(Bundle.main.executableURL)
        guard helper.executableURL?.lastPathComponent == "xctest" else { throw XCTSkip("Needs the macOS XCTest host") }
        let suite = Bundle(for: CrashRecoveryTests.self).bundleURL
        helper.arguments = ["-XCTest", "DBBrewServerTests.CrashRecoveryTests/testForcedExitReleasesOwnedPortsAndRecoversData", suite.path]
        var environment = ProcessInfo.processInfo.environment
        environment[childKey] = nonce.uuidString
        helper.environment = environment
        let transcript = root.appendingPathComponent("child.log")
        try Data().write(to: transcript)
        let output = try FileHandle(forWritingTo: transcript)
        defer { try? output.close() }
        helper.standardOutput = output
        helper.standardError = output
        let readyFile = root.appendingPathComponent("ready")
        var restarted: Store?
        do {
            try await witness.start(bystander, plan: plan, log: root.appendingPathComponent("witness.log"), brew: brew)
            let key = UUID().uuidString
            let seed = try exchange(bystander, "set other 0 0 \(key.count)\r\n\(key)\r\nquit", root: root)
            guard seed.contains("STORED") else { throw Problem("Could not seed independent cache") }
            try helper.run()
            let deadline = ContinuousClock.now.advanced(by: .seconds(120))
            while helper.isRunning && !fm.fileExists(atPath: readyFile.path) && ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            guard helper.isRunning, let info = try? JSONDecoder().decode(Ready.self, from: Data(contentsOf: readyFile)),
                  info.nonce == nonce, info.pid == helper.processIdentifier, info.pid > 1 else {
                throw Problem("Child did not finish initialization. \(Log.tail(transcript, bytes: 1200))")
            }
            let owned = items.flatMap(\.listeningPorts) + [info.fpmPort]
            guard owned.allSatisfy(Loopback.available) else { throw Problem("Not all fixture ports are listening") }
            if immediate {
                try Data().write(to: root.appendingPathComponent("exit-now"))
            } else {
                guard kill(info.pid, SIGKILL) == 0 else { throw Problem("Could not signal the test child") }
            }
            helper.waitUntilExit()
            XCTAssertEqual(helper.terminationReason, immediate ? .exit : .uncaughtSignal)
            XCTAssertEqual(helper.terminationStatus, immediate ? 73 : SIGKILL)
            let limit = ContinuousClock.now.advanced(by: .seconds(45))
            let pid = initial.runtime(web).appendingPathComponent("nginx.pid")
            let pgPID = root.appendingPathComponent("postgresql/store/postmaster.pid")
            let dump = root.appendingPathComponent("redis/store/dump.rdb")
            func released() -> Bool {
                (try? Loopback.check(owned)) != nil && !fm.fileExists(atPath: pid.path)
                    && !fm.fileExists(atPath: pgPID.path) && fm.fileExists(atPath: dump.path)
            }
            if !immediate {
                while !released() && ContinuousClock.now < limit { try await Task.sleep(nanoseconds: 100_000_000) }
                guard released() else { throw Problem("Guard did not drain temporary services \(owned). Inspect \(root.path)") }
                XCTAssertTrue(try exchange(bystander, "get other\r\nquit", root: root).contains(key))
            }
            let recovered = open(root)
            restarted = recovered
            XCTAssertEqual(recovered.workspace.services, items)
            // Start with Memcached (its graceful exit takes roughly a second)
            // to exercise the guard-lock wait, without sleeping in the test.
            let order = immediate ? Array(items.dropFirst()) + [web] : items
            for item in order {
                try await recovered.launch(item)
                try verify(item, brew: brew, nonce: nonce, writing: false)
            }
            try await recovered.shutdown()
            XCTAssertTrue(recovered.runner.active.isEmpty)
            XCTAssertTrue(try exchange(bystander, "get other\r\nquit", root: root).contains(key))
            try await witness.stop(bystander)
            XCTAssertNoThrow(try Loopback.check(owned + [bystander.port]))
            print("Recovered after \(immediate ? "abnormal exit" : "SIGKILL"): \(items.map { $0.engine.title }), PHP-FPM. Independent cache remained available.")
            try fm.removeItem(at: root)
        } catch {
            if helper.isRunning { try? Data().write(to: root.appendingPathComponent("cancel")) }
            try? await restarted?.shutdown()
            try? await witness.stop(bystander)
            print("Retained temporary recovery fixture \(root.path)")
            throw error
        }
    }
}
