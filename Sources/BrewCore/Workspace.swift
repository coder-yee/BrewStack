import Foundation

public enum Engine: String, Codable, CaseIterable, Sendable {
    case mysql, mariadb, postgresql, redis, mongodb = "mongodb-community", memcached, nginx, php

    public var title: String {
        switch self {
        case .mysql: return "MySQL"
        case .mariadb: return "MariaDB"
        case .postgresql: return "PostgreSQL"
        case .redis: return "Redis"
        case .mongodb: return "MongoDB"
        case .memcached: return "Memcached"
        case .nginx: return "Nginx"
        case .php: return "PHP"
        }
    }

    public var isDatabase: Bool { self != .php && self != .nginx }
    public var usesDataDirectory: Bool { isDatabase && self != .memcached }
    public var defaultPort: Int {
        switch self {
        case .mysql: return 3306
        case .mariadb: return 3307
        case .postgresql: return 5432
        case .redis: return 6379
        case .mongodb: return 27017
        case .memcached: return 11211
        case .nginx: return 80
        case .php: return 9000
        }
    }

}

public struct Instance: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let engine: Engine
    public var name: String
    public var formula: String
    public var port: Int
    public var tlsPort: Int
    public var directory: String
    public var sites: [Site]
    // Older workspaces and services without a cache limit omit this key.
    private var cacheSizeMB: Int?
    public var cacheMB: Int {
        get { cacheSizeMB ?? 64 }
        set { cacheSizeMB = newValue }
    }

    public init(engine: Engine, name: String, port: Int, tlsPort: Int = 443, directory: String = "") {
        id = UUID()
        self.engine = engine
        self.name = name
        self.formula = engine.rawValue
        self.port = port
        self.tlsPort = tlsPort
        self.directory = directory
        self.sites = []
    }

    public var ports: [Int] { engine == .nginx ? [port, tlsPort] : [port] }
    public var listeningPorts: [Int] {
        engine == .nginx && sites.contains(where: \.https) ? ports : [port]
    }
    public var key: String { id.uuidString }
}

public struct Workspace: Codable, Equatable, Sendable {
    public var instances: [Instance]
    public init(instances: [Instance] = []) { self.instances = instances }

    // Keep old PHP records on disk, but expose only user-managed services.
    // Resolving a UUID here lets old sites be edited and run without an eager migration.
    public var services: [Instance] {
        instances.filter { $0.engine != .php }.map { item in
            var service = item
            for index in item.sites.indices {
                let site = item.sites[index]
                if let formula = phpFormula(site.php) { service.sites[index].php = formula }
            }
            return service
        }
    }

    public func phpFormula(_ reference: String) -> String? {
        if Brew.family(reference) == Engine.php.rawValue { return reference }
        guard let id = UUID(uuidString: reference) else { return nil }
        return instances.first { $0.engine == .php && $0.id == id }?.formula
    }

    public var requiredFormulas: Set<String> {
        var names = Set(instances.map(\.formula))
        for site in instances.flatMap(\.sites) where site.isEnabled && site.proxyPort == nil {
            if let name = phpFormula(site.php) { names.insert(name) }
        }
        return names
    }

    public func make(_ engine: Engine, root: URL) -> Instance {
        let entries = engine == .php ? instances : services
        let used = Set(entries.flatMap(\.ports))
        func free(_ base: Int, other: Int = 0) -> Int {
            var port = base
            while used.contains(port) || port == other {
                if port == 80 { port = 8080 }
                else if port == 443 { port = 8443 }
                else { port += 1 }
            }
            return port
        }
        var name = engine.title
        var index = 1
        while entries.contains(where: { $0.name == name }) {
            index += 1
            name = "\(engine.title) \(index)"
        }
        let port = free(engine.defaultPort)
        var item = Instance(engine: engine, name: name, port: port, tlsPort: free(443, other: port))
        if engine.usesDataDirectory {
            item.directory = root.appendingPathComponent("Data/\(engine.rawValue)-\(item.key.prefix(8))").path
        }
        return item
    }

    public func dependencies(of item: Instance) -> [Instance] {
        let keys = Set(item.sites.filter(\.isEnabled).map(\.php))
        return instances.filter { $0.engine == .php && keys.contains($0.key) }
    }

    public func replacing(_ item: Instance) -> Workspace {
        var copy = self
        if let i = instances.firstIndex(where: { $0.id == item.id }) {
            copy.instances[i] = item
        } else { copy.instances.append(item) }
        return copy
    }

    // Keep unrelated instances editable even if a site folder is temporarily offline.
    public func validate() throws {
        var ports = Set<Int>(), ids = Set<UUID>(), names = Set<String>()
        var paths: [String] = []
        for instance in instances {
            guard ids.insert(instance.id).inserted, !instance.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (instance.engine == .php || names.insert(instance.name.lowercased()).inserted) else {
                throw Problem(tr("名称不能为空或重复。", "Enter a unique name for each service."))
            }
            guard Brew.family(instance.formula) == instance.engine.rawValue else {
                throw Problem(tr("请输入对应服务的 Homebrew 公式名称，例如 \(instance.engine.rawValue)。",
                                 "Enter a Homebrew formula for this service, such as \(instance.engine.rawValue)."))
            }
            for port in instance.ports {
                guard (1...65535).contains(port) else { throw Problem(tr("端口应在 1 到 65535 之间。", "Enter a port between 1 and 65535.")) }
                guard instance.engine == .php || ports.insert(port).inserted else {
                    throw Problem(tr("端口 \(port) 已被其他配置占用，请换一个端口。",
                                     "Port \(port) is already assigned. Choose a different port."))
                }
            }
            if instance.engine == .memcached {
                try Memcached.validate(cacheMB: instance.cacheMB)
            }
            if instance.engine.usesDataDirectory {
                guard instance.directory.hasPrefix("/"), !instance.directory.contains("\u{0}") else {
                    throw Problem(tr("数据目录需要使用绝对路径。", "Enter an absolute path for the data folder."))
                }
                let path = try Database.checkedDirectory(URL(fileURLWithPath: instance.directory)).path.lowercased()
                guard path != "/", !paths.contains(where: { $0 == path || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") }) else {
                    throw Problem(tr("每个数据库都需要独立的数据目录，不能重叠。",
                                     "Use separate data folders for each database. The folders must not overlap."))
                }
                paths.append(path)
            }
            guard instance.engine == .nginx || instance.sites.isEmpty else {
                throw Problem(tr("只有 HTTP 服务可以绑定站点。", "Only HTTP services can host sites."))
            }
            guard Set(instance.sites.map(\.id)).count == instance.sites.count else {
                throw Problem(tr("同一服务内的站点标识不能重复。", "Site IDs must be unique within a service."))
            }
            for site in instance.sites {
                if site.proxyPort == nil { _ = try SiteRules(site) }
                if !site.php.isEmpty && phpFormula(site.php) == nil {
                    throw Problem(tr("\(site.host) 正在使用此 PHP 配置，请先修改站点。",
                                     "\(site.host) uses this PHP configuration. Update the site first."))
                }
                if let target = site.proxyPort, instance.ports.contains(target) {
                    throw Problem(tr("反向代理不能指向当前 HTTP 服务。", "A reverse proxy cannot point to its own HTTP service."))
                }
            }
        }
    }

    public static func load(from root: URL) throws -> Workspace {
        let url = root.appendingPathComponent("workspace.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return Workspace() }
        let result = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try result.validate()
        return result
    }

    public func save(to root: URL) throws {
        try validate()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: root.appendingPathComponent("workspace.json"), options: .atomic)
    }
}
