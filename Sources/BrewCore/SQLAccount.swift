import Darwin
import Foundation

/// Local maintenance for the single administrator of a stopped DB Brew store.
/// No network connection is used. The caller manages the normal server lifecycle.
public enum SQLAccount {
    private static let fm = FileManager.default

    public static func change(kind: DatabaseKind, plan: LaunchPlan, currentUser: String,
                              username: String, password: String, runtime: URL) async throws {
        try validate(kind: kind, currentUser: currentUser, username: username, password: password)
        let store = try managedStore(kind, plan.run)
        _ = try Database.checkedDirectory(runtime)
        let lock = open(store.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw invalidStore }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw unavailable }
        try Task.checkCancellation()

        // The socket must fit sockaddr_un even when Application Support has a long path.
        let temporary = URL(fileURLWithPath: "/private/tmp/dbbrew-sql-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        if kind == .postgresql {
            try await postgres(plan.run.executable, store, temporary, currentUser, username, password)
        } else {
            try await mysql(kind, plan.run.executable, store, temporary, currentUser, username, password,
                            log: runtime.appendingPathComponent("service.log"))
        }
    }

    private static var invalidStore: Problem {
        Problem(tr("请先完成此数据库的初始化并核对数据目录。", "Initialize this database and check its data folder first."))
    }

    private static var unavailable: Problem {
        Problem(tr("无法维护数据库，请确认数据库已完全停止并检查数据目录。", "Make sure the database has stopped and check the data folder."))
    }

    private static var rejected: Problem {
        Problem(tr("无法确认账户修改。请检查当前管理员账户、新用户名是否已占用及密码要求。",
                   "Could not verify the change. Check the administrator, username availability and password policy."))
    }

    public static func validate(kind: DatabaseKind, currentUser: String, username: String, password: String) throws {
        guard [.mysql, .mariadb, .postgresql].contains(kind) else { throw invalidStore }
        for name in [currentUser, username] {
            guard name.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_-]{0,31}/#) != nil else {
                throw Problem(tr("账户名应为 1 至 32 个英文字母、数字、下划线或连字符，首位不能是连字符。",
                                 "Use 1–32 ASCII letters, digits, underscores or hyphens. Do not start with a hyphen."))
            }
        }
        guard (1...128).contains(password.utf8.count), password.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem(tr("密码需为 1 至 128 个 UTF-8 字节，不能包含控制字符。",
                             "Use 1–128 UTF-8 bytes without control characters."))
        }
        if kind == .postgresql {
            guard !username.lowercased().hasPrefix("pg_"), !["public", "none"].contains(username.lowercased()),
                  !password.hasPrefix("SCRAM-SHA-256$"), password.wholeMatch(of: #/md5[0-9a-fA-F]{32}/#) == nil else {
                throw Problem(tr("请勿使用 PostgreSQL 保留的账户名或预生成的密码哈希。",
                                 "Avoid reserved PostgreSQL names or precomputed password hashes."))
            }
        }
    }

    private static func managedStore(_ kind: DatabaseKind, _ command: Command) throws -> URL {
        let server = command.executable
        let args = command.arguments
        let data: String
        if kind == .postgresql {
            guard server.lastPathComponent == "postgres", let index = args.firstIndex(of: "-D"),
                  args.indices.contains(index + 1) else { throw invalidStore }
            data = args[index + 1]
        } else {
            guard ["mysqld", "mariadbd"].contains(server.lastPathComponent),
                  let option = args.first(where: { $0.hasPrefix("--datadir=") }) else { throw invalidStore }
            data = String(option.dropFirst("--datadir=".count))
        }
        guard data.hasPrefix("/"), !data.utf8.contains(0), server.isFileURL else { throw invalidStore }
        let store = URL(fileURLWithPath: data, isDirectory: true)
        let root = try Database.checkedDirectory(store.deletingLastPathComponent())
        let marker = root.appendingPathComponent(".db-brew-database.json")
        let complete = root.appendingPathComponent(".db-brew-initialized")
        func owned(_ item: URL, _ type: FileAttributeType) -> Bool {
            guard let attrs = try? fm.attributesOfItem(atPath: item.path) else { return false }
            return attrs[.type] as? FileAttributeType == type && (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid()
        }
        guard store.lastPathComponent == "store", owned(store, .typeDirectory),
              owned(marker, .typeRegular), owned(complete, .typeRegular),
              let record = try? JSONDecoder().decode(Database.Identity.self, from: Data(contentsOf: marker)),
              record.validFormat, record.kind == kind else { throw invalidStore }
        if kind == .postgresql {
            guard !fm.fileExists(atPath: store.appendingPathComponent("postmaster.pid").path) else { throw unavailable }
        } else {
            guard !((try fm.contentsOfDirectory(atPath: store.path)).contains { $0.hasSuffix(".pid") }) else { throw unavailable }
        }
        return store
    }

    private static func process(_ executable: URL, _ args: [String], in dir: URL) -> Process {
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        p.currentDirectoryURL = dir
        p.environment = ["HOME": dir.path, "TMPDIR": dir.path, "LC_ALL": "C",
                         "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "MYSQL_HISTFILE": "/dev/null"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        return p
    }

    // Never hand admin queries to Runner's service log. Read only the bounded
    // successful result; diagnostics can contain quoted SQL or password data.
    private static func confirm(_ command: Process, query: String, marker: String) async throws {
        let input = Pipe(), output = Pipe()
        command.standardInput = input
        command.standardOutput = output
        try command.run()
        defer { if command.isRunning { command.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: Data((query + "\n").utf8))
        try input.fileHandleForWriting.close()
        try await wait(for: command)
        let response = output.fileHandleForReading.readDataToEndOfFile()
        guard command.terminationStatus == 0, response.range(of: Data(marker.utf8)) != nil else { throw rejected }
    }

    private static func wait(for process: Process) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw unavailable }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static func postgres(_ server: URL, _ data: URL, _ dir: URL,
                                 _ old: String, _ new: String, _ password: String) async throws {
        let marker = UUID().uuidString
        let escaped = password.replacingOccurrences(of: "'", with: "''")
        var statements = ["BEGIN", "SET LOCAL search_path = pg_catalog",
                          "SELECT 1 / count(*) FROM pg_authid WHERE oid=10 AND rolname='\(old)' AND rolsuper"]
        // PostgreSQL cannot rename the session role. Change session identity
        // within this transaction only, keeping the original OID and grants.
        if old != new {
            let temporary = "dbbrew_" + UUID().uuidString
            statements += ["CREATE ROLE \"\(temporary)\" NOLOGIN SUPERUSER",
                           "SET SESSION AUTHORIZATION \"\(temporary)\"",
                           "ALTER ROLE \"\(old)\" RENAME TO \"\(new)\"",
                           "SET SESSION AUTHORIZATION \"\(new)\"",
                           "DROP ROLE \"\(temporary)\""]
        }
        statements += ["ALTER ROLE \"\(new)\" LOGIN PASSWORD '\(escaped)'", "COMMIT",
                       "SELECT '\(marker)' FROM pg_catalog.pg_authid WHERE oid=10 AND rolname='\(new)' AND rolpassword LIKE 'SCRAM-SHA-256$%'"]
        let command = process(server, ["--single", "-D", data.path, "-c", "data_directory=\(data.path)",
            "-c", "standard_conforming_strings=on", "-c", "password_encryption=scram-sha-256",
            "-c", "log_statement=none", "-c", "log_min_error_statement=panic",
            "-c", "logging_collector=off", "-c", "log_destination=stderr", "postgres"], in: dir)
        try await confirm(command, query: statements.joined(separator: "; ") + ";", marker: marker)
    }

    private static func secret(_ value: String, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(value.utf8))
    }

    private static func mysql(_ kind: DatabaseKind, _ server: URL, _ data: URL, _ dir: URL,
                              _ old: String, _ new: String, _ password: String, log: URL) async throws {
        let bin = server.deletingLastPathComponent()
        let clients = kind == .mariadb ? ["mariadb", "mysql"] : ["mysql"]
        guard let client = clients.map({ bin.appendingPathComponent($0) }).first(where: {
            fm.isExecutableFile(atPath: $0.path) && $0.resolvingSymlinksInPath().path.hasPrefix(bin.resolvingSymlinksInPath().path + "/")
        }) else {
            throw Problem(tr("此安装缺少数据库客户端，请检查所选版本。", "The selected installation is missing the database client."))
        }
        let initFile = dir.appendingPathComponent("setup.sql")
        let credentials = dir.appendingPathComponent("client.cnf")
        let socket = dir.appendingPathComponent("local.sock")
        let hosts = "(Host IN ('localhost','127.0.0.1','::1') OR LOWER(Host)=LOWER(@@hostname))"
        let hex = password.utf8.map { String(format: "%02x", $0) }.joined()
        // Account names have already passed the ASCII allowlist. SQL QUOTE
        // handles arbitrary printable UTF-8 secrets, quotes and backslashes.
        var script = """
        SET SESSION sql_mode='';
        SET NAMES utf8mb4;
        SET SESSION group_concat_max_len=65536;
        SET @oldname='\(old)', @newname='\(new)', @pwd=CONVERT(0x\(hex) USING utf8mb4);
        SET @can_rename=(CAST(@newname AS BINARY)=CAST(@oldname AS BINARY) OR NOT EXISTS(SELECT 1 FROM mysql.user WHERE CAST(User AS BINARY)=CAST(@newname AS BINARY)));
        SET @valid=(@can_rename AND EXISTS(SELECT 1 FROM mysql.user WHERE CAST(User AS BINARY)=CAST(@oldname AS BINARY) AND Host='localhost' AND Super_priv='Y'));
        SELECT GROUP_CONCAT(CONCAT(QUOTE(User),'@',QUOTE(Host),' IDENTIFIED BY ',QUOTE(@pwd))) INTO @passwords FROM mysql.user WHERE CAST(User AS BINARY)=CAST(@oldname AS BINARY) AND \(hosts) AND @valid;
        SELECT GROUP_CONCAT(CONCAT(QUOTE(User),'@',QUOTE(Host),' TO ',QUOTE(@newname),'@',QUOTE(Host))) INTO @renames FROM mysql.user WHERE CAST(User AS BINARY)=CAST(@oldname AS BINARY) AND \(hosts) AND @valid;
        SET @change=CONCAT('ALTER USER ',@passwords);
        PREPARE account_change FROM @change;
        EXECUTE account_change;
        """ + "\n"
        if old != new {
            script += """
            SET @rename_sql=CONCAT('RENAME USER ',@renames);
            PREPARE account_rename FROM @rename_sql;
            EXECUTE account_rename;
            """ + "\n"
        }
        let escaped = password.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        try secret(script, to: initFile)
        try secret("[client]\nuser=\"\(new)\"\npassword=\"\(escaped)\"\n", to: credentials)

        let args = ["--no-defaults", "--basedir=\(bin.deletingLastPathComponent().path)", "--datadir=\(data.path)",
                    "--socket=\(socket.path)", "--pid-file=\(dir.path)/service.pid", "--skip-networking",
                    "--skip-log-bin", "--general-log=OFF", "--slow-query-log=OFF", "--event-scheduler=OFF",
                    "--innodb-buffer-pool-size=64M", "--performance-schema=OFF", "--init-file=\(initFile.path)"]
            + (kind == .mysql ? ["--mysqlx=0", "--persisted-globals-load=OFF"] : [])
        let service = process(server, args, in: dir)
        try ServiceGuard.supervise(service, engine: kind == .mysql ? .mysql : .mariadb, log: log)
        try service.run()
        var failure: Error?
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while !fm.fileExists(atPath: socket.path) {
                guard service.isRunning, ContinuousClock.now < deadline else { throw unavailable }
                try await Task.sleep(nanoseconds: 75_000_000)
            }
            let marker = UUID().uuidString
            let command = process(client, ["--defaults-file=\(credentials.path)", "--protocol=SOCKET",
                "--socket=\(socket.path)", "--default-character-set=utf8mb4", "--connect-timeout=10",
                "--batch", "--skip-column-names"], in: dir)
            let oldGone = old == new ? "" : " AND NOT EXISTS(SELECT 1 FROM mysql.user WHERE User='\(old)' AND \(hosts))"
            let query = "SELECT '\(marker)' FROM mysql.user WHERE User='\(new)' AND Host='localhost' AND Super_priv='Y'\(oldGone);"
            try await confirm(command, query: query, marker: marker)
        } catch { failure = error }
        if service.isRunning { service.terminate() }
        try await Task { try await wait(for: service) }.value
        if let failure { throw failure }
    }
}
