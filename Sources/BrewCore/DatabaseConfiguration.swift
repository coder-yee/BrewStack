import Darwin
import Foundation

/// A service owns its tuning file. The data store, endpoints and authentication
/// policy stay under app control, including when a user edits the file in Finder.
public struct DatabaseConfiguration: Sendable {
    public let kind: DatabaseKind
    private let runtime: URL

    public init(kind: DatabaseKind, runtime: URL) {
        self.kind = kind
        self.runtime = runtime
    }

    public var file: URL {
        switch kind {
        case .mysql, .mariadb: return runtime.appendingPathComponent("my.cnf")
        case .postgresql: return runtime.appendingPathComponent("postgresql.conf")
        case .redis: return runtime.appendingPathComponent("redis.conf")
        case .mongodb: return runtime.appendingPathComponent("mongod.conf")
        }
    }

    public var defaults: String {
        switch kind {
        case .mysql, .mariadb:
            return """
            [mysqld]
            innodb_buffer_pool_size = 64M
            max_connections = 32
            performance_schema = OFF
            # max_allowed_packet = 64M
            # character_set_server = utf8mb4

            """
        case .postgresql:
            return """
            shared_buffers = 32MB
            max_connections = 32
            # work_mem = 4MB
            # maintenance_work_mem = 64MB

            """
        case .redis:
            return """
            timeout 0
            tcp-keepalive 300
            # maxmemory 256mb
            # maxmemory-policy noeviction

            """
        case .mongodb:
            return """
            storage:
              wiredTiger:
                engineConfig:
                  cacheSizeGB: 0.3
            # operationProfiling:
            #   slowOpThresholdMs: 100

            """
        }
    }

    private var unsafe: Problem {
        Problem(tr("无法安全读写 \(file.lastPathComponent)，请检查文件类型、所有者和权限。",
                   "Check the file type, ownership and permissions of \(file.lastPathComponent)."))
    }

    private func prepareDirectory() throws {
        let directory = try Database.checkedDirectory(runtime)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try fm.attributesOfItem(atPath: runtime.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = attributes[.posixPermissions] as? Int, mode & 0o022 == 0 else { throw unsafe }
    }

    private func read() throws -> String? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw unsafe
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
              info.st_size <= Self.limit,
              let text = String(data: try handle.readToEnd() ?? Data(), encoding: .utf8) else { throw unsafe }
        return text
    }

    /// Publish a complete file in one operation. Exclusive rename on first use
    /// also protects concurrent first launches from overwriting an existing file.
    private func write(_ text: String, replacing expected: String?) throws {
        let staged = runtime.appendingPathComponent(".config-\(UUID())")
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw unsafe }
        defer { try? FileManager.default.removeItem(at: staged) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        if let expected {
            guard let current = try read(), current.utf8.elementsEqual(expected.utf8) else {
                throw Problem(tr("配置文件已在其他位置修改，请重新打开。", "Configuration changed elsewhere. Reopen the file."))
            }
            guard rename(staged.path, file.path) == 0 else { throw unsafe }
        } else if renamex_np(staged.path, file.path, UInt32(RENAME_EXCL)) != 0 && errno != EEXIST {
            throw unsafe
        }
    }

    /// Return the actual text even when it needs repair, so the editor can open it.
    public func load() throws -> String {
        try prepareDirectory()
        if let previous = try read() { return previous }
        try write(defaults, replacing: nil)
        guard let text = try read() else { throw unsafe }
        return text
    }

    public func replace(_ text: String, expecting original: String) throws {
        try validate(text)
        try prepareDirectory()
        try write(text, replacing: original)
    }

    /// Apply only to the server command. Initialization still uses the original
    /// isolated bootstrap arguments and cannot be redirected by a tuning file.
    public func arguments(_ original: [String]) throws -> [String] {
        try validate(load())
        switch kind {
        case .mysql, .mariadb:
            let replaced = ["--innodb-buffer-pool-size=", "--max-connections=", "--performance-schema="]
            return ["--defaults-file=" + file.path] + original.filter { arg in
                arg != "--no-defaults" && !replaced.contains(where: arg.hasPrefix)
            }
        case .postgresql:
            var args: [String] = []
            var i = 0
            while i < original.count {
                if original[i] == "-c", i + 1 < original.count,
                   ["shared_buffers=", "max_connections="].contains(where: original[i + 1].hasPrefix) {
                    i += 2
                } else {
                    args.append(original[i])
                    i += 1
                }
            }
            return args + ["-c", "config_file=" + file.path]
        case .redis:
            return [file.path] + original
        case .mongodb:
            var args = original
            if let i = args.firstIndex(of: "--wiredTigerCacheSizeGB"), i + 1 < args.count {
                args.removeSubrange(i...i + 1)
            }
            return ["--config", file.path] + args
        }
    }

    private static let limit = 262_144

    private enum Value {
        case integer, nonnegative, positive, number, size, boolean, word, words, snapshots, mongoCache

        func accepts(_ value: String) -> Bool {
            switch self {
            case .integer: return value.wholeMatch(of: #/-?[0-9]+/#) != nil
            case .nonnegative: return value.wholeMatch(of: #/[0-9]+/#) != nil
            case .positive: return value.wholeMatch(of: #/[0-9]+/#) != nil && (Int(value) ?? 0) > 0
            case .number: return value.wholeMatch(of: #/-?[0-9]+(?:\.[0-9]+)?/#) != nil
            case .size: return value.wholeMatch(of: #/[0-9]+(?:[kKmMgGtT][bB]?|[bB])?/#) != nil
            case .boolean: return ["yes", "no", "on", "off", "true", "false", "0", "1"].contains(value.lowercased())
            case .word: return value.wholeMatch(of: #/[A-Za-z0-9_.+:/-]+/#) != nil
            case .words: return value.wholeMatch(of: #/[A-Za-z0-9_.,+:/ -]*/#) != nil
            case .snapshots: return value.wholeMatch(of: #/[0-9]+[ \t]+[0-9]+(?:[ \t]+[0-9]+[ \t]+[0-9]+)*/#) != nil
            case .mongoCache: return value.wholeMatch(of: #/[0-9]+(?:\.[0-9]+)?/#) != nil && (Double(value) ?? 0) >= 0.25
            }
        }
    }

    /// Explicit tunables avoid server-specific shortcuts for file inclusion,
    /// plugins, scripts, authentication overrides and extra network listeners.
    private var settings: [String: Value] {
        var values: [String: Value] = [:]
        func allow(_ type: Value, _ names: String) {
            for name in names.split(separator: " ") { values[String(name)] = type }
        }
        switch kind {
        case .mysql, .mariadb:
            allow(.positive, "max_connections table_open_cache table_definition_cache")
            allow(.integer, "wait_timeout interactive_timeout connect_timeout max_connect_errors net_read_timeout net_write_timeout")
            allow(.integer, "max_user_connections thread_cache_size innodb_flush_log_at_trx_commit innodb_lock_wait_timeout")
            allow(.integer, "innodb_read_io_threads innodb_write_io_threads innodb_io_capacity innodb_io_capacity_max")
            allow(.size, "thread_stack max_allowed_packet join_buffer_size sort_buffer_size read_buffer_size read_rnd_buffer_size")
            allow(.size, "tmp_table_size max_heap_table_size key_buffer_size innodb_buffer_pool_size innodb_log_buffer_size")
            allow(.boolean, "performance_schema innodb_file_per_table innodb_strict_mode")
            allow(.word, "character_set_server collation_server default_time_zone default_storage_engine innodb_flush_method")
            allow(.words, "sql_mode")
            allow(.number, "long_query_time")
        case .postgresql:
            allow(.positive, "max_connections max_worker_processes")
            allow(.size, "shared_buffers work_mem maintenance_work_mem effective_cache_size temp_buffers wal_buffers min_wal_size max_wal_size")
            allow(.integer, "max_parallel_workers max_parallel_workers_per_gather max_parallel_maintenance_workers default_statistics_target")
            allow(.number, "checkpoint_completion_target random_page_cost seq_page_cost cpu_tuple_cost")
            allow(.word, "statement_timeout lock_timeout idle_in_transaction_session_timeout checkpoint_timeout wal_compression")
            allow(.word, "timezone log_timezone log_min_messages client_encoding synchronous_commit huge_pages")
            allow(.words, "default_transaction_isolation")
            allow(.boolean, "jit autovacuum track_counts track_activities")
        case .redis:
            allow(.positive, "maxclients databases hz")
            allow(.nonnegative, "timeout tcp-keepalive tcp-backlog maxmemory-samples slowlog-max-len")
            allow(.integer, "slowlog-log-slower-than")
            allow(.nonnegative, "active-expire-effort latency-monitor-threshold")
            allow(.size, "maxmemory")
            allow(.word, "maxmemory-policy loglevel")
            allow(.boolean, "activedefrag rdbcompression rdbchecksum stop-writes-on-bgsave-error lazyfree-lazy-eviction")
            allow(.boolean, "lazyfree-lazy-expire lazyfree-lazy-server-del lazyfree-lazy-user-del dynamic-hz")
            allow(.snapshots, "save")
        case .mongodb:
            allow(.mongoCache, "storage.wiredTiger.engineConfig.cacheSizeGB")
            allow(.word, "storage.wiredTiger.collectionConfig.blockCompressor")
            allow(.words, "net.compression.compressors")
            allow(.boolean, "storage.wiredTiger.indexConfig.prefixCompression systemLog.quiet systemLog.traceAllExceptions")
            allow(.positive, "net.maxIncomingConnections")
            allow(.integer, "systemLog.verbosity operationProfiling.slowOpThresholdMs")
            allow(.number, "operationProfiling.slowOpSampleRate")
            allow(.word, "operationProfiling.mode")
        }
        return values
    }

    public var supportedOptions: [String] { settings.keys.sorted() }

    public func validate(_ text: String) throws {
        guard text.utf8.count <= Self.limit, !text.utf8.contains(0) else {
            throw Problem(tr("配置文件不能超过 256 KB 或包含空字符。", "Configuration must be at most 256 KB and contain no NUL bytes."))
        }
        let rules = settings
        var section = false
        var emptyParent: Int?
        var containers: [(indent: Int, name: String)] = []
        var seen: Set<String> = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (index, raw) in lines.enumerated() {
            let bad = Problem(tr("第 \(index + 1) 行的格式或选项不受支持。请在服务设置中修改端口、路径和认证。",
                                 "Invalid or unsupported setting on line \(index + 1). Manage ports, paths and authentication in service settings."))
            guard raw.utf8.count <= 1024, !raw.contains("\r"), !raw.contains("\\"),
                  raw.unicodeScalars.allSatisfy({ $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }) else { throw bad }
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let key: String
            var value: String
            switch kind {
            case .mysql, .mariadb, .postgresql:
                if kind != .postgresql {
                    if line.hasPrefix(";") { continue }
                    if line == "[mysqld]" || line == "[server]" || (kind == .mariadb && line == "[mariadbd]") {
                        section = true
                        continue
                    }
                    guard section else { throw bad }
                }
                let parts = line.prefix { $0 != "#" }.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw bad }
                key = parts[0].trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "-", with: "_")
                value = parts[1].trimmingCharacters(in: .whitespaces)
                if let quote = value.first, quote == "'" || quote == "\"", value.count >= 2, value.last == quote {
                    value = String(value.dropFirst().dropLast())
                }
            case .redis:
                let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard parts.count == 2 else { throw bad }
                key = parts[0].lowercased()
                value = String(parts[1])
            case .mongodb:
                guard !raw.contains("\t") else { throw bad }
                let parts = line.prefix { $0 != "#" }.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { throw bad }
                let indent = raw.prefix { $0 == " " }.count
                if let emptyParent, indent <= emptyParent { throw bad }
                emptyParent = nil
                while let parent = containers.last, parent.indent >= indent { containers.removeLast() }
                guard containers.isEmpty == (indent == 0) else { throw bad }
                let name = parts[0].trimmingCharacters(in: .whitespaces)
                guard name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9]*/#) != nil else { throw bad }
                key = (containers.map(\.name) + [name]).joined(separator: ".")
                value = parts[1].trimmingCharacters(in: .whitespaces)
                if value.isEmpty {
                    guard rules.keys.contains(where: { $0.hasPrefix(key + ".") }), seen.insert(key).inserted else { throw bad }
                    containers.append((indent, name))
                    emptyParent = indent
                    continue
                }
            }
            guard let rule = rules[key], seen.insert(key).inserted || (kind == .redis && key == "save") else { throw bad }
            guard rule.accepts(value) else {
                throw Problem(tr("第 \(index + 1) 行的 \(key) 值无效。", "Invalid value for \(key) on line \(index + 1)."))
            }
        }
        if emptyParent != nil {
            throw Problem(tr("MongoDB 配置项缺少子项。", "A MongoDB configuration section is empty."))
        }
    }
}
