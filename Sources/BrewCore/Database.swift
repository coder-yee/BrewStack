import Darwin
import Foundation

public enum Memcached {
    static func validate(cacheMB: Int) throws {
        guard cacheMB > 0, Int32(exactly: cacheMB) != nil else {
            throw Problem(tr("请输入有效的缓存容量（MB）。", "Enter a valid cache size in MB."))
        }
    }

    public static func prepare(prefix: URL, port: Int, cacheMB: Int) throws -> LaunchPlan {
        guard (1...65535).contains(port) else { throw Problem(tr("端口应在 1 到 65535 之间。", "Enter a port between 1 and 65535.")) }
        try validate(cacheMB: cacheMB)
        let binary = prefix.appendingPathComponent("bin/memcached")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            throw Problem(tr("未找到 Memcached，请检查所选 Homebrew 版本。",
                             "Could not find Memcached. Check the selected Homebrew version."))
        }
        return LaunchPlan(run: Command(binary, [
            "-l", "127.0.0.1", "-p", String(port), "-U", "0", "-m", String(cacheMB)
        ]))
    }
}

public enum DatabaseKind: String, CaseIterable, Codable, Sendable {
    case mysql, mariadb, postgresql, redis, mongodb
}

public enum Database {
    private static let fm = FileManager.default
    static let marker = ".db-brew-database.json"
    private static let initialized = ".db-brew-initialized"

    struct Identity: Codable {
        var format: Int
        let kind: DatabaseKind
        let version: String
        let id: UUID
        // Stored with the data folder, so changing the app row cannot reset access.
        var login: [String: String]?

        // Earlier builds ignore unknown JSON keys, including access rules.
        // Only allow them to open databases that have no managed credentials.
        var validFormat: Bool { format == (login == nil ? 1 : 2) }
    }

    /// Only prepares a plan. Run setup in order, stopping on the first failure.
    /// This is the base initialization plan. The app uses DatabaseProfile
    /// to bind its configuration, access rules and the data folder together.
    public static func prepare(kind: DatabaseKind, prefix: URL, data: URL, runtime: URL,
                               port: Int, formula: String = "") throws -> LaunchPlan {
        try basePlan(kind: kind, prefix: prefix, data: data, runtime: runtime, port: port,
                     formula: formula, usesProfile: false)
    }

    static func basePlan(kind: DatabaseKind, prefix: URL, data: URL, runtime: URL,
                         port: Int, formula: String, usesProfile: Bool) throws -> LaunchPlan {
        guard (1...65535).contains(port) else { throw Problem(tr("端口应在 1 到 65535 之间。", "Enter a port between 1 and 65535.")) }
        let keg = prefix.resolvingSymlinksInPath()
        let root = try checkedDirectory(data)
        let work = try checkedDirectory(runtime)
        guard prefix.isFileURL, !overlaps(root, work), !overlaps(root, keg), !overlaps(work, keg) else {
            throw Problem(tr("数据目录、运行目录和 Homebrew 软件目录不能重叠。",
                             "The data, runtime and Homebrew installation folders must not overlap."))
        }

        func tool(_ names: String...) throws -> URL {
            for name in names {
                let url = keg.appendingPathComponent(name)
                var directory: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue,
                   fm.isExecutableFile(atPath: url.path) { return url }
            }
            throw Problem(tr("没有找到可执行的 \(names[0])，请检查所选 Homebrew 版本。",
                             "Could not find an executable at \(names[0]). Check the selected Homebrew version."))
        }

        // Keep bookkeeping outside the actual engine directory. initdb requires an empty folder.
        let store = root.appendingPathComponent("store", isDirectory: true)
        let server: URL
        let bootstrap: Command?
        let base = ["--no-defaults", "--basedir=\(keg.path)", "--datadir=\(store.path)"]
        switch kind {
        case .mysql:
            server = try tool("bin/mysqld")
            bootstrap = Command(server, base + ["--initialize-insecure"])
        case .mariadb:
            server = try tool("bin/mariadbd", "bin/mysqld")
            let installer = try tool("bin/mariadb-install-db", "bin/mysql_install_db", "scripts/mariadb-install-db")
            bootstrap = Command(installer, base + ["--auth-root-authentication-method=normal", "--skip-test-db"])
        case .postgresql:
            server = try tool("bin/postgres")
            bootstrap = Command(try tool("bin/initdb"), ["-D", store.path, "--username=postgres",
                "--auth=trust", "--encoding=UTF8", "--locale=C", "--no-clean"])
        case .redis:
            server = try tool("bin/redis-server")
            bootstrap = nil
        case .mongodb:
            server = try tool("bin/mongod")
            bootstrap = nil
        }

        let version = compatibility(kind, keg: keg, formula: formula)
        let identity = try identify(root: root, store: store, kind: kind, version: version)
        guard usesProfile || identity.login == nil else {
            throw Problem(tr("该目录已设置访问控制，请使用数据库的账户配置启动。",
                             "Use the database profile to start this access-controlled data folder."))
        }
        let ready = root.appendingPathComponent(initialized)
        var setup: [Command] = []
        if let bootstrap {
            if try type(of: ready) == .typeRegular {
                let signature = kind == .postgresql ? "PG_VERSION" : "mysql"
                guard try type(of: store.appendingPathComponent(signature)) ==
                        (kind == .postgresql ? .typeRegular : .typeDirectory) else {
                    throw Problem(tr("数据库文件不完整，请检查数据目录或使用备份恢复。",
                                     "Some database files are missing. Check the data folder or restore a backup."))
                }
            } else {
                guard try type(of: ready) == nil, try fm.contentsOfDirectory(atPath: store.path).isEmpty else {
                    throw Problem(tr("数据库初始化未完成。已保留原文件，请查看日志并选择新的空目录重试。",
                                     "Database setup did not finish. Your files are intact. Check the log and try again with a new, empty folder."))
                }
                // A failed bootstrap can leave a plausible system schema. Never infer success from it.
                setup = [bootstrap, Command(URL(fileURLWithPath: "/usr/bin/touch"), [ready.path])]
            }
        }

        let args: [String]
        switch kind {
        case .mysql, .mariadb:
            let socket = try socketPath(work, id: identity.id)
            args = base + ["--bind-address=127.0.0.1", "--port=\(port)", "--socket=\(socket)",
                "--innodb-buffer-pool-size=64M", "--max-connections=32", "--performance-schema=OFF"]
                + (kind == .mysql ? ["--mysqlx=0", "--persisted-globals-load=OFF"] : [])
        case .postgresql:
            args = ["-D", store.path, "-h", "127.0.0.1", "-p", String(port),
                    "-c", "unix_socket_directories=", "-c", "shared_buffers=32MB", "-c", "max_connections=32"]
        case .redis:
            args = ["--bind", "127.0.0.1", "--port", String(port), "--dir", store.path,
                    "--daemonize", "no", "--protected-mode", "yes"]
        case .mongodb:
            args = ["--dbpath", store.path, "--bind_ip", "127.0.0.1", "--port", String(port),
                    "--nounixsocket", "--wiredTigerCacheSizeGB", "0.3"]
        }
        return LaunchPlan(setup: setup, run: Command(server, args))
    }

    // Prefer the resolved Cellar version over the formula. An unversioned formula can
    // move to a new release series during brew upgrade without changing its name.
    private static func compatibility(_ kind: DatabaseKind, keg: URL, formula: String) -> String {
        let series = kind == .postgresql || kind == .redis ? 1 : 2
        let version = keg.lastPathComponent.prefix { $0.isNumber || $0 == "." }
        let name = formula.isEmpty ? keg.lastPathComponent : formula
        let components = version.isEmpty ? name.split(separator: "@").dropFirst().first ?? "" : version
        return components.isEmpty ? name : components.split(separator: ".").prefix(series).joined(separator: ".")
    }

    private static func identify(root: URL, store: URL, kind: DatabaseKind, version: String) throws -> Identity {
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = root.appendingPathComponent(marker)
        if try fm.contentsOfDirectory(atPath: root.path).isEmpty {
            let identity = Identity(format: 1, kind: kind, version: version, id: UUID())
            try JSONEncoder().encode(identity).write(to: file, options: .withoutOverwriting)
            try fm.createDirectory(at: store, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            return identity
        }
        guard try type(of: file) == .typeRegular,
              let identity = try? JSONDecoder().decode(Identity.self, from: Data(contentsOf: file)),
              identity.validFormat, try type(of: store) == .typeDirectory else {
            throw Problem(tr("数据目录非空或缺少有效标识。请选择空目录，或本工具创建的数据库目录。",
                             "This folder contains data the app cannot identify. Choose an empty folder or a database folder created by this app."))
        }
        guard identity.kind == kind, identity.version == version else {
            throw Problem(tr("该目录属于 \(identity.kind.rawValue) \(identity.version)，请使用匹配的版本或选择空目录。",
                             "This folder belongs to \(identity.kind.rawValue) \(identity.version). Use the matching version or choose an empty folder."))
        }
        return identity
    }

    // FileManager.fileExists follows symlinks, including links into someone else's database.
    private static func type(of url: URL) throws -> FileAttributeType? {
        do { return try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    static func checkedDirectory(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), url.host?.isEmpty != false,
              !url.pathComponents.contains(".."), url.path.rangeOfCharacter(from: .controlCharacters) == nil,
              try type(of: url) != .typeSymbolicLink else {
            throw Problem(tr("请选择有效的本地目录，不能使用符号链接。",
                             "Choose a valid local folder. Symbolic links are not supported."))
        }
        // On macOS resolvingSymlinksInPath() leaves an entire missing path unchanged.
        // Resolve the nearest existing ancestor before comparing sibling/parent paths.
        var ancestor = url
        var tail: [String] = []
        while ancestor.path != "/", try type(of: ancestor) == nil {
            tail.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        var canonical = ancestor.resolvingSymlinksInPath()
        for part in tail.reversed() { canonical.appendPathComponent(part, isDirectory: true) }
        guard canonical.pathComponents.count > 2, canonical.path != fm.homeDirectoryForCurrentUser.path,
              canonical.path != fm.temporaryDirectory.resolvingSymlinksInPath().path,
              !["/Volumes", "/Users"].contains(canonical.deletingLastPathComponent().path) else {
            throw Problem(tr("请使用独立的子目录存放数据库。", "Use a dedicated subfolder for the database."))
        }
        var parent = canonical.deletingLastPathComponent()
        while parent.path != "/" {
            if fm.fileExists(atPath: parent.appendingPathComponent(marker).path) {
                throw Problem(tr("不能将目录放在已有数据库内部。", "Choose a folder outside the existing database."))
            }
            parent.deleteLastPathComponent()
        }
        return canonical
    }

    private static func overlaps(_ first: URL, _ second: URL) -> Bool {
        let a = first.path.lowercased() + "/", b = second.path.lowercased() + "/"
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    private static func socketPath(_ runtime: URL, id: UUID) throws -> String {
        // Darwin's sockaddr_un.sun_path only has 104 bytes, including the terminator.
        var directory = runtime
        var name = "db.sock"
        if runtime.appendingPathComponent(name).path.utf8.count >= 104 {
            directory = URL(fileURLWithPath: "/private/tmp/dbbrew-\(geteuid())", isDirectory: true)
            name = "\(id.uuidString).sock"
        }
        if try type(of: directory) == nil {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = attributes[.posixPermissions] as? Int, mode & 0o022 == 0 else {
            throw Problem(tr("数据库通信目录权限不安全，请检查 \(directory.path)。",
                             "The database socket folder has unsafe permissions. Check \(directory.path)."))
        }
        return directory.appendingPathComponent(name).path
    }
}
