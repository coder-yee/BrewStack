import Foundation
import CryptoKit
import Darwin

public extension Engine {
    var databaseKind: DatabaseKind? {
        self == .mongodb ? .mongodb : DatabaseKind(rawValue: rawValue)
    }
}

public struct DatabaseLogin: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable { case disabled, password, account }
    public let mode: Mode
    public let username: String

    public init(mode: Mode, username: String) {
        self.mode = mode
        self.username = username
    }

    public static func initial(_ engine: Engine) -> Self {
        switch engine {
        case .mysql, .mariadb: return Self(mode: .disabled, username: "root")
        case .postgresql: return Self(mode: .disabled, username: "postgres")
        default: return Self(mode: .disabled, username: "")
        }
    }

    public static func validName(_ text: String) -> Bool {
        text.wholeMatch(of: #/[A-Za-z0-9_][A-Za-z0-9_-]{0,31}/#) != nil
    }

    public func validate(engine: Engine, password: String) throws {
        if mode == .disabled {
            guard [.mongodb, .memcached, .redis].contains(engine) else {
                throw Problem(tr("请设置管理员密码。", "Set an administrator password."))
            }
            return
        }
        guard engine.isDatabase, mode == .account || engine == .redis else {
            throw Problem(tr("该数据库不支持此认证模式。", "Unsupported authentication mode."))
        }
        if mode == .password && !username.isEmpty {
            throw Problem(tr("仅密码模式下请留空账户。", "Leave the username empty in password-only mode."))
        }
        if mode == .account {
            guard Self.validName(username) else {
                throw Problem(tr("账户名限 1–32 位字母、数字、下划线或连字符，不能以连字符开头。",
                                 "Use 1–32 ASCII letters, digits, underscores or hyphens. Do not start with a hyphen."))
            }
            if engine == .redis, username.lowercased() == "default" {
                throw Problem(tr("Redis 的 default 账户用于仅密码模式，请使用其他名称。",
                                 "Redis reserves default for password-only access. Choose a different name."))
            }
        }
        guard (1...128).contains(password.utf8.count), password.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Problem(tr("密码应为 1–128 字节，不能含控制字符。",
                             "Use a password of 1–128 bytes without control characters."))
        }
        if engine == .memcached, password.contains(":") || password.contains(where: \.isWhitespace) {
            throw Problem(tr("Memcached 密码不能含空白或冒号。",
                             "Memcached passwords cannot contain whitespace or colons."))
        }
    }
}

/// One data folder retains its authentication settings even when it is
/// attached to a new app row. Only Memcached has no persistent data folder.
public struct DatabaseProfile: Sendable {
    public let item: Instance
    public let runtime: URL
    public init(item: Instance, runtime: URL) {
        self.item = item
        self.runtime = runtime
    }

    public var config: DatabaseConfiguration? {
        item.engine.databaseKind.map { DatabaseConfiguration(kind: $0, runtime: runtime) }
    }

    private var directory: URL { URL(fileURLWithPath: item.directory, isDirectory: true) }
    private var access: URL {
        item.engine == .memcached ? runtime.appendingPathComponent("memcached.auth")
            : directory.appendingPathComponent(Database.marker)
    }
    private var legacy: URL { directory.appendingPathComponent(".db-brew-redis-password.conf") }
    private static var invalid: Problem {
        Problem(tr("数据库账户记录无效或权限不安全，请检查数据目录。",
                   "Invalid or insecure account record. Check the data folder."))
    }

    private func identity(_ bytes: Data) throws -> Database.Identity {
        guard let value = try? JSONDecoder().decode(Database.Identity.self, from: bytes),
              value.kind == item.engine.databaseKind, value.validFormat else { throw Self.invalid }
        return value
    }

    public func login() throws -> DatabaseLogin {
        _ = try Database.checkedDirectory(access.deletingLastPathComponent())
        return try login(from: Self.read(access, privateOnly: item.engine == .memcached))
    }

    private func login(from data: Data?) throws -> DatabaseLogin {
        guard let data else { return .initial(item.engine) }
        if item.engine == .memcached {
            if data.isEmpty { return .initial(.memcached) }
            guard let line = String(data: data, encoding: .utf8), line.hasSuffix("\n"),
                  let separator = line.firstIndex(of: ":") else { throw Self.invalid }
            let entry = DatabaseLogin(mode: .account, username: String(line[..<separator]))
            try entry.validate(engine: .memcached, password: String(line[line.index(after: separator)...].dropLast()))
            return entry
        }
        guard let fields = try identity(data).login else { return .initial(item.engine) }
        guard let raw = fields["mode"], let mode = DatabaseLogin.Mode(rawValue: raw),
              let username = fields["username"] else { throw Self.invalid }
        let entry = DatabaseLogin(mode: mode, username: username)
        try entry.validate(engine: item.engine, password: "check")
        if mode == .disabled, item.engine == .mongodb, !username.isEmpty, !DatabaseLogin.validName(username) {
            throw Self.invalid
        }
        return entry
    }

    public func prepare(prefix: URL) throws -> LaunchPlan {
        if item.engine == .memcached {
            let base = try Memcached.prepare(prefix: prefix, port: item.port, cacheMB: item.cacheMB)
            guard try login().mode == .account else { return base }
            return LaunchPlan(run: Command(base.run.executable, base.run.arguments + ["-B", "ascii", "-Y", access.path]))
        }
        guard let kind = item.engine.databaseKind, let config else { throw Self.invalid }
        let base = try Database.basePlan(kind: kind, prefix: prefix, data: directory, runtime: runtime,
                                         port: item.port, formula: item.formula, usesProfile: true)
        var args = try config.arguments(base.run.arguments)
        guard let bytes = try Self.read(access) else { throw Self.invalid }
        let entry = try login(from: bytes)
        if entry.mode != .disabled {
            switch kind {
            case .postgresql:
                let hba = directory.appendingPathComponent(".db-brew-pg_hba.conf")
                let rules = "host all all 127.0.0.1/32 scram-sha-256\n"
                try Self.ensure(rules, at: hba)
                args += ["-c", "hba_file=" + hba.path]
            case .mongodb:
                args.append("--auth")
            case .redis:
                guard let digest = try identity(bytes).login?["sha256"],
                      digest.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else { throw Self.invalid }
                if !Self.supportsRedisACL(prefix) {
                    guard entry.mode == .password, let content = try Self.read(legacy, privateOnly: true),
                          !content.isEmpty, Self.digest(content) == digest else { throw Self.invalid }
                    args += ["--include", legacy.path]
                } else {
                    let acl = runtime.appendingPathComponent("users.acl")
                    let version = Self.redisVersion(prefix)
                    let channels = version.major > 6 || version.minor >= 2 ? " &*" : ""
                    let named = entry.mode == .account
                    let line = (named ? "user default reset off\n" : "") +
                        "user \(named ? entry.username : "default") reset on #\(digest) ~*\(channels) +@all\n"
                    try Self.ensure(line, at: acl)
                    args += ["--aclfile", acl.path]
                }
            case .mysql, .mariadb: break // Native account tables control authentication.
            }
        }
        return LaunchPlan(setup: base.setup, run: Command(base.run.executable, args))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func supportsRedisACL(_ prefix: URL) -> Bool {
        redisVersion(prefix).major >= 6
    }

    private static func redisVersion(_ prefix: URL) -> (major: Int, minor: Int) {
        let version = prefix.resolvingSymlinksInPath().lastPathComponent.split(separator: ".")
        return (version.first.flatMap { Int($0) } ?? 6, version.dropFirst().first.flatMap { Int($0) } ?? 0)
    }

    public struct Change {
        fileprivate let path: URL
        fileprivate let old: Data?
        fileprivate let new: Data

        public func rollback() throws {
            guard try DatabaseProfile.read(path) == new else { throw DatabaseProfile.invalid }
            if let old { try DatabaseProfile.write(old, to: path) }
            else { try FileManager.default.removeItem(at: path) }
        }
    }

    /// Called after prepare has checked the engine, data identity and version.
    /// Native SQL/Mongo credentials never enter the app's persistent files.
    public func record(_ entry: DatabaseLogin, password: String, prefix: URL,
                       expecting old: DatabaseLogin) throws -> [Change] {
        try entry.validate(engine: item.engine, password: password)
        let parent = try Database.checkedDirectory(access.deletingLastPathComponent())
        let fm = FileManager.default
        if item.engine == .memcached {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let data = try Self.read(access, privateOnly: item.engine == .memcached)
        guard try login(from: data) == old else {
            throw Problem(tr("账户已变更，请重新打开。", "The account changed. Reopen the settings."))
        }
        var changes: [Change] = []
        let next: Data
        if item.engine == .memcached {
            next = entry.mode == .disabled ? Data() : Data("\(entry.username):\(password)\n".utf8)
        } else {
            guard let data else { throw Self.invalid }
            var info = try identity(data)
            var fields = ["mode": entry.mode.rawValue, "username": entry.username]
            if item.engine == .redis {
                if Self.supportsRedisACL(prefix) {
                    if entry.mode != .disabled {
                        fields["sha256"] = Self.digest(Data(password.utf8))
                    } else {
                        let acl = runtime.appendingPathComponent("users.acl")
                        if let previous = try Self.read(acl, privateOnly: true) {
                            changes.append(Change(path: acl, old: previous, new: Data()))
                        }
                    }
                } else {
                    guard entry.mode != .account else {
                        throw Problem(tr("Redis 6 及以上支持命名账户，请选择仅密码模式。",
                                         "Named accounts require Redis 6 or later. Choose password only."))
                    }
                    let escaped = password.utf8.map { String(format: "\\x%02x", $0) }.joined()
                    let content = entry.mode == .disabled ? "" : "requirepass \"\(escaped)\"\n"
                    // Older Redis reads a cleartext directive. Verify the entire generated
                    // file before inclusion so a truncated or modified file fails closed.
                    let bytes = Data(content.utf8)
                    if entry.mode != .disabled { fields["sha256"] = Self.digest(bytes) }
                    changes.append(Change(path: legacy, old: try Self.read(legacy, privateOnly: true), new: bytes))
                }
            }
            info.format = 2
            info.login = fields
            next = try JSONEncoder().encode(info)
        }
        changes.append(Change(path: access, old: data, new: next))
        var applied: [Change] = []
        do {
            for change in changes {
                try Self.write(change.new, to: change.path)
                applied.append(change)
            }
        } catch {
            for change in applied.reversed() { try change.rollback() }
            throw error
        }
        return changes
    }

    private static func ensure(_ value: String, at url: URL) throws {
        let bytes = Data(value.utf8)
        if try read(url, privateOnly: true) != bytes { try write(bytes, to: url) }
    }

    private static func read(_ url: URL, privateOnly: Bool = false) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw invalid
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & (privateOnly ? 0o077 : 0o022) == 0,
              info.st_size <= 65536 else { throw invalid }
        return try handle.readToEnd() ?? Data()
    }

    private static func write(_ bytes: Data, to path: URL) throws {
        let tmp = path.deletingLastPathComponent().appendingPathComponent(".login-\(UUID())")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try handle.write(contentsOf: bytes)
        try handle.close()
        guard rename(tmp.path, path.path) == 0 else { throw invalid }
    }
}
