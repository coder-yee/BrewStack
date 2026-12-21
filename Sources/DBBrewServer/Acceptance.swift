#if DEBUG
import BrewCore
import Darwin
import Foundation

/// Explicit debug-only smoke tests. Never installs packages or opens the saved workspace.
@MainActor enum Acceptance {
    private struct Check: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static func test(_ names: [String]) async throws {
        guard let brew = Brew.detect() else { throw Problem("NOT_INSTALLED Homebrew") }
        let fm = FileManager.default
        let logs = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent(".build/acceptance/\(UUID().uuidString)")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        print("LOGS \(logs.path)")
        let requests = names.isEmpty ? Engine.allCases.map(\.rawValue) : names
        var cases = [(Engine, URL)]()
        var failed = 0
        for name in requests {
            let formula = name == "mongodb" ? Engine.mongodb.rawValue : name
            guard let family = Brew.family(formula), let engine = Engine(rawValue: family),
                  let prefix = brew.installed(formula) else {
                print("NOT_INSTALLED \(name)")
                failed += 1
                continue
            }
            cases.append((engine, prefix))
        }
        let php = cases.filter { $0.0 == .php }.map { $0.1 }
        for (index, entry) in cases.enumerated() {
            let (engine, prefix) = entry
            let label = "\(engine.title) \(prefix.lastPathComponent)"
            let trial = Trial(brew: brew, logs: logs.appendingPathComponent("\(index)-\(engine.rawValue)"))
            print("TEST \(label)")
            do {
                try fm.createDirectory(at: trial.logs, withIntermediateDirectories: false)
                try fm.createDirectory(at: trial.root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } catch {
                failed += 1
                print("FAIL \(label) · could not create scratch folders")
                continue
            }
            do {
                switch engine {
                case .memcached: try await trial.cache(prefix)
                case .nginx: try await trial.web(prefix, php: php)
                case .php: try await trial.php(prefix)
                default: try await trial.database(engine, prefix, php: php.first)
                }
                try await trial.finish()
                print("PASS \(label) · shutdown verified")
            } catch {
                failed += 1
                // Runner errors can contain raw server diagnostics. Keep these in the local logs.
                print("FAIL \(label) · \((error as? Check)?.message ?? "see service log") · \(trial.logs.path)")
                do { try await trial.finish() }
                catch { print("FAIL cleanup · retained \(trial.root.path)") }
            }
        }
        if failed > 0 { throw Problem("FAIL \(failed) of \(requests.count) requested services. Logs: \(logs.path)") }
    }

    @MainActor private final class Trial {
        let brew: Brew
        let logs: URL
        let root = URL(fileURLWithPath: "/private/tmp/dbbrew-test-\(UUID().uuidString)", isDirectory: true)
        let runner = Runner()
        let token = UUID().uuidString
        var items = [Instance]()
        var clientID = 0

        init(brew: Brew, logs: URL) {
            self.brew = brew
            self.logs = logs
        }

        func make(_ engine: Engine, sites: [Site] = []) throws -> Instance {
            let used = Set(items.flatMap(\.listeningPorts))
            for _ in 0..<100 {
                let port = Int.random(in: 20000...48000)
                var item = Instance(engine: engine, name: "\(engine.rawValue)-\(port)", port: port)
                item.sites = sites
                if sites.contains(where: \.https) { item.tlsPort = Int.random(in: 20000...48000) }
                guard item.tlsPort != port, used.isDisjoint(with: item.listeningPorts),
                      (try? Loopback.check(item.listeningPorts)) != nil else { continue }
                items.append(item)
                return item
            }
            throw Check("No free loopback port")
        }

        func start(_ item: Instance, _ plan: LaunchPlan) async throws {
            print("START \(item.engine.title) 127.0.0.1:\(item.port)")
            try await runner.start(item, plan: plan, log: logs.appendingPathComponent(item.name + ".log"), brew: brew)
            guard runner.active.contains(item.id) else { throw Check("Process exited during startup") }
        }

        func finish() async throws {
            // Attempt every shutdown even if one process takes longer than expected.
            for item in items.reversed() { try? await runner.stop(item) }
            guard runner.active.isEmpty, items.flatMap(\.listeningPorts).allSatisfy({ !Loopback.available($0) }) else {
                throw Check("Shutdown incomplete")
            }
            try FileManager.default.removeItem(at: root)
        }

        func client(_ prefix: URL, _ names: [String], _ args: [String]) async throws -> String {
            let fm = FileManager.default
            guard let binary = names.map({ prefix.appendingPathComponent($0) }).first(where: { fm.isExecutableFile(atPath: $0.path) })
            else { throw Check("Missing client \(names[0])") }
            clientID += 1
            let base = logs.appendingPathComponent("\(clientID)-\(binary.lastPathComponent)")
            let output = base.appendingPathExtension("out")
            let errors = base.appendingPathExtension("err")
            try Data().write(to: output, options: .withoutOverwriting)
            try Data().write(to: errors, options: .withoutOverwriting)
            let out = try FileHandle(forWritingTo: output)
            let err = try FileHandle(forWritingTo: errors)
            defer { try? out.close(); try? err.close() }
            let p = Process()
            p.executableURL = binary
            p.arguments = args
            p.currentDirectoryURL = root
            p.environment = Command(binary, args).serviceEnvironment(["HOME": root.path, "TMPDIR": root.path, "LC_ALL": "en_US.UTF-8",
                             "PATH": "\(brew.prefix.path)/bin:/usr/bin:/bin", "CI": "1",
                             "CAROOT": root.appendingPathComponent("ca").path,
                             "MONGOSH_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"])
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = err
            try p.run()
            defer { if p.isRunning { p.terminate() } }
            let end = ContinuousClock.now.advanced(by: .seconds(binary.lastPathComponent == "mkcert" ? 90 : 20))
            while p.isRunning {
                guard ContinuousClock.now < end else { throw Check("\(binary.lastPathComponent) timed out") }
                try await Task.sleep(nanoseconds: 40_000_000)
            }
            guard p.terminationStatus == 0 else { throw Check("\(binary.lastPathComponent) exited \(p.terminationStatus)") }
            return try String(contentsOf: output, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func database(_ engine: Engine, _ prefix: URL, php: URL?) async throws {
            var item = try make(engine)
            let data = root.appendingPathComponent("临时 数据")
            item.directory = data.path
            let profile = DatabaseProfile(item: item, runtime: root.appendingPathComponent("run"))
            let port = String(item.port)
            let local = ["-h", "127.0.0.1", "-p", port]
            let probe: [String], write: [String], read: [String], tools: [String], args: [String]
            var source = prefix
            let sql = "CREATE TABLE probe(probe_token varchar(64)); INSERT INTO probe VALUES ('\(token)');"
            switch engine {
            case .postgresql:
                tools = ["bin/psql"]
                args = local + ["-X", "-w", "-qAt", "-U", "postgres", "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c"]
                probe = ["SHOW data_directory"]
                write = [sql]
                read = ["SELECT probe_token FROM probe"]
            case .mysql, .mariadb:
                tools = engine == .mysql ? ["bin/mysql"] : ["bin/mariadb", "bin/mysql"]
                args = ["--no-defaults", "--protocol=TCP", "--host=127.0.0.1", "--port=\(port)",
                        "--user=root", "--batch", "--skip-column-names", "--connect-timeout=4", "--execute"]
                probe = ["SELECT @@datadir"]
                write = ["CREATE DATABASE dbbrew_probe; USE dbbrew_probe; " + sql]
                read = ["SELECT probe_token FROM dbbrew_probe.probe"]
            case .redis:
                tools = ["bin/redis-cli"]
                args = local + ["--raw"]
                probe = ["CONFIG", "GET", "dir"]
                write = ["SET", "probe", token]
                read = ["GET", "probe"]
            case .mongodb:
                source = brew.prefix
                tools = ["opt/mongosh/bin/mongosh", "bin/mongosh"]
                args = ["mongodb://127.0.0.1:\(port)/dbbrew_probe?directConnection=true&serverSelectionTimeoutMS=4000",
                        "--quiet", "--norc", "--eval"]
                probe = ["print(db.adminCommand({getCmdLineOpts:1}).parsed.storage.dbPath)"]
                write = ["db.probe.insertOne({value:'\(token)'})"]
                read = ["print(db.probe.findOne().value)"]
            default: throw Check("Unsupported engine")
            }
            let useWire = engine == .mongodb && !tools.contains {
                FileManager.default.isExecutableFile(atPath: source.appendingPathComponent($0).path)
            }
            for initial in [true, false] {
                let plan = try profile.prepare(prefix: prefix)
                guard initial || plan.setup.isEmpty else { throw Check("Unexpected second initialization") }
                try await start(item, plan)
                if useWire {
                    try mongo(item, store: data.appendingPathComponent("store"), insert: initial)
                    try await runner.stop(item)
                    continue
                }
                let reported = try await client(source, tools, args + probe)
                let folder = URL(fileURLWithPath: String(reported.split(separator: "\n").last ?? ""))
                guard folder.resolvingSymlinksInPath().path == data.appendingPathComponent("store").resolvingSymlinksInPath().path
                else { throw Check("Refusing write outside test data directory") }
                if initial {
                    _ = try await client(source, tools, args + write)
                    if engine == .redis { _ = try await client(source, tools, args + ["SAVE"]) }
                }
                guard try await client(source, tools, args + read) == token else { throw Check("Read-back mismatch") }
                if let php, !initial, engine == .mysql || engine == .mariadb {
                    let code = """
                    $db = new PDO('mysql:host=127.0.0.1;port=\(port);dbname=dbbrew_probe', 'root', '');
                    echo $db->query('SELECT probe_token FROM probe')->fetchColumn();
                    """
                    let phpResult = try await client(php, ["bin/php"], ["-n", "-r", code])
                    guard phpResult == token else { throw Check("PHP PDO read-back mismatch") }
                    print("PASS PHP PDO → \(engine.title) after restart")
                }
                try await runner.stop(item)
            }
            print("PASS \(engine.title) write, read, restart and persistence")
        }

        func cache(_ prefix: URL) async throws {
            var first = try make(.memcached), other = try make(.memcached)
            first.cacheMB = 32
            other.cacheMB = 16
            let next = brew.localFormulas().filter { !$0.contains("/") && Brew.family($0) == "memcached" }
                .compactMap { brew.installed($0) }.first { $0.path != prefix.path } ?? prefix
            let plan = try DatabaseProfile(item: other, runtime: root.appendingPathComponent("second")).prepare(prefix: next)
            try await start(first, DatabaseProfile(item: first, runtime: root.appendingPathComponent("first")).prepare(prefix: prefix))
            try await start(other, plan)
            let get = "get \(token)\r\nquit\r\n"
            let put = "set \(token) 0 30 3\r\none\r\n" + get
            guard try exchange(first, put).contains("STORED\r\nVALUE \(token) 0 3\r\none\r\nEND"),
                  try exchange(other, get) == "END\r\n",
                  try exchange(other, put.replacingOccurrences(of: "\r\none\r\n", with: "\r\ntwo\r\n")).contains("\r\ntwo\r\n")
            else { throw Check("Cache isolation failed") }
            try await runner.stop(other)
            try await start(other, plan)
            guard try exchange(other, get) == "END\r\n", try exchange(first, get).contains("\r\none\r\n")
            else { throw Check("Cache restart failed") }
            print("PASS Memcached independent ports and restart · \(prefix.lastPathComponent), \(next.lastPathComponent)")
        }

        @discardableResult func php(_ prefix: URL) async throws -> Instance {
            let item = try make(.php)
            guard try await client(prefix, ["bin/php"], ["-n", "-r", "echo PHP_SAPI;"]) == "cli"
            else { throw Check("PHP CLI failed") }
            try await start(item, Web.fpm(prefix: prefix, runtime: root.appendingPathComponent("php-\(item.port)"), port: item.port))
            return item
        }

        func web(_ prefix: URL, php: [URL]) async throws {
            let upstream = root.appendingPathComponent("upstream")
            try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: false)
            try "upstream-\(token)".write(to: upstream.appendingPathComponent("probe.txt"), atomically: true, encoding: .utf8)
            let backend = try make(.nginx, sites: [Site(host: "proxy.test", root: upstream.path, php: "")])
            try await start(backend, Web.nginx(prefix: prefix, runtime: root.appendingPathComponent("backend"),
                                               sites: backend.sites, http: backend.port, https: backend.tlsPort,
                                               phpPorts: [:], mkcert: nil))

            let mkcert = brew.installed("mkcert")
            let site = root.appendingPathComponent("Web 项目")
            try FileManager.default.createDirectory(at: site, withIntermediateDirectories: false)
            try token.write(to: site.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
            try "<?php echo '\(token)-' . PHP_SAPI . '-' . PHP_VERSION;".write(to: site.appendingPathComponent("index.php"),
                                                          atomically: true, encoding: .utf8)
            let item = try make(.nginx, sites: [
                Site(host: "static.test", root: site.path, php: "", https: mkcert != nil),
                Site(host: "proxy.test", root: "", php: "", proxyPort: backend.port)
            ])
            var sites = item.sites
            var ports: [String: Int] = [:]
            @MainActor func serve() async throws {
                let tool = mkcert?.appendingPathComponent("bin/mkcert")
                let plan = try Web.nginx(prefix: prefix, runtime: root.appendingPathComponent("nginx"), sites: sites,
                                         http: item.port, https: item.tlsPort, phpPorts: ports, mkcert: tool)
                // Sign in a process with a test-only CAROOT. Never use or trust the user's CA.
                var checks = [Command]()
                for step in plan.setup {
                    if let mkcert, step.executable == tool {
                        guard step.arguments.count == 6, step.arguments[0] == "-cert-file",
                              step.arguments[2] == "-key-file", step.arguments[4] == "-ecdsa", step.arguments[5] == "static.test"
                        else { throw Check("Unexpected certificate operation") }
                        try FileManager.default.createDirectory(at: root.appendingPathComponent("ca"), withIntermediateDirectories: true)
                        _ = try await client(mkcert, ["bin/mkcert"], step.arguments)
                    } else {
                        guard step.executable == plan.run.executable else { throw Check("Unexpected Nginx setup command") }
                        checks.append(step)
                    }
                }
                try await start(item, LaunchPlan(setup: checks, run: plan.run))
            }
            @MainActor func request(_ host: String, _ path: String = "/") throws -> String {
                try exchange(item, "GET \(path) HTTP/1.0\r\nHost: \(host)\r\nConnection: close\r\n\r\n")
            }
            try await serve()
            guard try request("static.test").hasSuffix("\r\n\r\n" + token),
                  try request("missing.test").prefix(12).hasSuffix(" 404") else { throw Check("Host routing failed") }
            print("PASS Nginx static site and unknown Host rejection")
            let rejected = try request("static.test", "/index.php")
            guard rejected.prefix(12).hasSuffix(" 404"), !rejected.contains(token) else { throw Check("Static PHP file exposed") }
            print("PASS Static site rejects PHP source")
            guard try request("proxy.test", "/probe.txt").hasSuffix("\r\n\r\nupstream-\(token)")
            else { throw Check("Reverse proxy response mismatch") }
            print("PASS Nginx reverse proxy 127.0.0.1:\(item.port) → 127.0.0.1:\(backend.port)")
            if mkcert != nil {
                let address = "static.test:\(item.tlsPort)"
                let reply = try await client(URL(fileURLWithPath: "/usr/bin"), ["curl"], [
                    "-q", "--noproxy", "*", "--resolve", "\(address):127.0.0.1",
                    "--cacert", root.appendingPathComponent("ca/rootCA.pem").path,
                    "--max-time", "5", "--silent", "--show-error", "--fail", "https://\(address)/"
                ])
                guard reply == token else { throw Check("HTTPS response mismatch") }
                print("PASS HTTPS \(address) verified with a temporary mkcert CA")
            } else { print("SKIP HTTPS · mkcert not installed") }
            if !php.isEmpty {
                try await runner.stop(item)
                var expected: [(String, String)] = []
                for (index, keg) in php.enumerated() {
                    let fpm = try await self.php(keg)
                    let host = "php\(index).test"
                    ports[fpm.key] = fpm.port
                    sites.append(Site(host: host, root: site.path, php: fpm.key))
                    let version = try await client(keg, ["bin/php"], ["-n", "-r", "echo PHP_VERSION;"])
                    expected.append((host, version))
                }
                try await serve()
                for (host, version) in expected {
                    guard try request(host).hasSuffix("\r\n\r\n\(token)-fpm-fcgi-\(version)") else {
                        throw Check("FastCGI failed for \(host) \(version)")
                    }
                    print("PASS Nginx → PHP-FPM \(host) \(version)")
                }
            }
        }

        // Minimal MongoDB OP_MSG fallback for standalone mongod without mongosh.
        // Check complete typed BSON fields, including the private dbPath before writing.
        func mongo(_ item: Instance, store: URL, insert: Bool) throws {
            func little<T: FixedWidthInteger>(_ number: T) -> Data {
                withUnsafeBytes(of: number.littleEndian) { Data($0) }
            }
            func field(_ type: UInt8, _ key: String, _ bytes: Data) -> Data {
                Data([type]) + Data(key.utf8) + Data([0]) + bytes
            }
            func document(_ bytes: Data) -> Data {
                little(Int32(bytes.count + 5)) + bytes + Data([0])
            }
            func string(_ key: String, _ value: String) -> Data {
                field(2, key, little(Int32(value.utf8.count + 1)) + Data(value.utf8) + Data([0]))
            }
            func one(_ key: String) -> Data { field(16, key, little(Int32(1))) }
            @MainActor func command(_ fields: Data, db: String = "admin") throws -> Data {
                let body = Data(repeating: 0, count: 5) + document(fields + string("$db", db))
                let header = [body.count + 16, 1, 0, 2013].reduce(into: Data()) { $0.append(little(Int32($1))) }
                let response = try transfer(item, header + body, framed: true)
                guard response.count >= 26, response[8..<16] == header[4..<8] + header[12..<16],
                      response.range(of: field(1, "ok", little(Double(1).bitPattern))) != nil
                else { throw Check("MongoDB command failed") }
                return response
            }
            _ = try command(one("ping"))
            let options = try command(one("getCmdLineOpts"))
            guard options.range(of: string("dbPath", store.resolvingSymlinksInPath().path)) != nil
            else { throw Check("Refusing MongoDB write outside test data directory") }
            let value = string("value", token)
            if insert {
                let docs = document(field(3, "0", document(value)))
                let result = try command(string("insert", "probe") + field(4, "documents", docs), db: "dbbrew_probe")
                guard result.range(of: one("n")) != nil else { throw Check("MongoDB insert failed") }
            }
            let rows = try command(string("find", "probe") + one("limit"), db: "dbbrew_probe")
            guard rows.range(of: value) != nil else { throw Check("MongoDB read-back mismatch") }
            print("PASS MongoDB OP_MSG · \(insert ? "ping, insert and find" : "find after restart")")
        }

        func exchange(_ item: Instance, _ request: String) throws -> String {
            String(decoding: try transfer(item, Data(request.utf8)), as: UTF8.self)
        }

        // Direct loopback TCP avoids DNS, hosts edits and system HTTP proxy settings.
        func transfer(_ item: Instance, _ bytes: Data, framed: Bool = false) throws -> Data {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Check("Socket failed") }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0), yes: Int32 = 1
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_port = UInt16(item.port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let length = socklen_t(addr.sin_len)
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  withUnsafePointer(to: &addr, { pointer in
                      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
                  }) == 0 else { throw Check("Loopback connection failed") }
            guard bytes.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == bytes.count
            else { throw Check("Short socket write") }
            var reply = Data(), chunk = [UInt8](repeating: 0, count: 4096)
            while reply.count < 65536 {
                let n = recv(fd, &chunk, 4096, 0)
                guard n >= 0 else { throw Check("Socket read failed") }
                if n == 0 && !framed { return reply }
                guard n > 0 else { throw Check("Incomplete reply") }
                reply.append(contentsOf: chunk.prefix(n))
                if framed && reply.count >= 4 {
                    let count = Int(reply.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
                    if reply.count == count { return reply }
                }
            }
            throw Check("Oversized reply")
        }
    }
}
#endif
