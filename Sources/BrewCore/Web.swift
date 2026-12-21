import Foundation
import CryptoKit

public struct Site: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var host: String
    public var root: String
    public var php: String
    public var https: Bool
    public var proxyPort: Int?
    public var indexFiles: String
    public var rewriteRules: String
    /// The user's selection survives a stopped Nginx process and app relaunch.
    public var isEnabled: Bool

    // macOS already resolves localhost. It can name a virtual host and a
    // certificate, but must never be sent to the hosts file helper.
    var isLocalhost: Bool { Self.isLocalhost(host) }

    private static func isLocalhost(_ name: String) -> Bool { name.lowercased() == "localhost" }

    static func validHost(_ name: String) -> Bool {
        isLocalhost(name) || ManagedHosts.validHost(name)
    }

    public init(id: UUID = UUID(), host: String, root: String, php: String,
                https: Bool = false, proxyPort: Int? = nil,
                indexFiles: String = "", rewriteRules: String = "", isEnabled: Bool = true) {
        self.id = id
        self.host = host
        self.root = root
        self.php = php
        self.https = https
        self.proxyPort = proxyPort
        self.indexFiles = indexFiles
        self.rewriteRules = rewriteRules
        self.isEnabled = isEnabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(UUID.self, forKey: .id),
                  host: try values.decode(String.self, forKey: .host),
                  root: try values.decode(String.self, forKey: .root),
                  php: try values.decode(String.self, forKey: .php),
                  https: try values.decode(Bool.self, forKey: .https),
                  proxyPort: try values.decodeIfPresent(Int.self, forKey: .proxyPort),
                  indexFiles: try values.decodeIfPresent(String.self, forKey: .indexFiles) ?? "",
                  rewriteRules: try values.decodeIfPresent(String.self, forKey: .rewriteRules) ?? "",
                  isEnabled: try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true)
    }
}

public enum Web {
    private static func checkPort(_ port: Int) throws {
        guard (1...65535).contains(port) else { throw Problem(tr("端口应在 1 到 65535 之间。", "Enter a port between 1 and 65535.")) }
    }

    public static func validate(_ sites: [Site]) throws {
        var names = Set<String>()
        for site in sites {
            guard Site.validHost(site.host) else {
                throw Problem(tr("请输入本地主机名，例如 localhost、hello 或 shop.test，不含协议、端口或路径。",
                                 "Enter a local hostname such as localhost, hello or shop.test. Omit the protocol, port and path."))
            }
            guard names.insert(site.host.lowercased()).inserted else {
                throw Problem(tr("域名 \(site.host) 在当前 HTTP 服务中重复。",
                                 "This HTTP service already has a site named \(site.host)."))
            }
            if let port = site.proxyPort {
                try checkPort(port)
                continue
            }
            if !site.php.isEmpty && UUID(uuidString: site.php) == nil &&
                Brew.family(site.php) != Engine.php.rawValue {
                throw Problem(tr("\(site.host) 的 PHP 配置无效，请重新选择。",
                                 "Choose a valid PHP configuration for \(site.host)."))
            }
            _ = try SiteRules(site)
            // The only user path interpolated into nginx.conf is a quoted literal.
            let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\"\\$"))
            guard site.root.hasPrefix("/"), site.root.rangeOfCharacter(from: unsafe) == nil else {
                throw Problem(tr("\(site.host) 的站点目录须为绝对路径，不能包含双引号、反斜杠、$ 或控制字符。",
                                 "Use an absolute path for \(site.host). The path cannot contain double quotes, backslashes, $ or control characters."))
            }
            guard site.isEnabled else { continue }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: site.root, isDirectory: &directory),
                  directory.boolValue, URL(fileURLWithPath: site.root).resolvingSymlinksInPath().path != "/" else {
                throw Problem(tr("请选择有效的站点目录。当前路径为 \(site.root)",
                                 "Choose a valid site folder. The current path is \(site.root)"))
            }
        }
    }

    /// Multiple HTTP services on different ports may share a hostname.
    public static func hosts(existing: String, sites: [Site]) throws -> String {
        try Hosts.render(existing: existing, sites: sites)
    }

    private static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    public static func fpm(prefix: URL, runtime: URL, port: Int, ini: URL? = nil) throws -> LaunchPlan {
        try checkPort(port)
        try makeDirectory(runtime)
        let config = runtime.appendingPathComponent("php-fpm.conf")
        let text = """
        [global]
        daemonize = no
        pid = php-fpm.pid
        error_log = php-fpm.log

        [dbbrew]
        listen = 127.0.0.1:\(port)
        listen.allowed_clients = 127.0.0.1
        pm = ondemand
        pm.max_children = 8
        pm.process_idle_timeout = 10s
        security.limit_extensions = .php
        catch_workers_output = yes

        """
        try text.write(to: config, atomically: true, encoding: .utf8)
        let binary = prefix.appendingPathComponent("sbin/php-fpm")
        let args = ["-p", runtime.path, "-y", config.path] + (ini.map { ["-c", $0.path] } ?? [])
        return LaunchPlan(setup: [Command(binary, args + ["-t"])],
                          run: Command(binary, args + ["-F"]))
    }

    // Only the loopback fallback server reports which sites its worker serves.
    // No site names, paths or raw IDs are exposed by the probe.
    static func siteRevision(_ sites: [Site]) -> String {
        // A domain, route or project folder can change without changing its UUID.
        // Disabled sites also affect whether Nginx owns a TLS listener.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(sites) else { return UUID().uuidString }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    public static func nginx(prefix: URL, runtime: URL, sites: [Site], http: Int, https: Int,
                             phpPorts: [String: Int], mkcert: URL?, reloading: Bool = false) throws -> LaunchPlan {
        try validate(sites)
        try checkPort(http)
        try checkPort(https)
        guard http != https else { throw Problem(tr("HTTP 和 HTTPS 需要不同的端口。", "Use different ports for HTTP and HTTPS.")) }
        var commands: [Command] = []
        let probe = "add_header X-DB-Brew-Sites \"\(siteRevision(sites))\" always;"
        var servers = ["server { listen 127.0.0.1:\(http) default_server; server_name _; return 404; \(probe) }"]
        // Keep inherited listeners even with no enabled sites. A reload must
        // never require the unprivileged master to bind 80 or 443 again.
        if sites.contains(where: \.https) {
            servers.append("server { listen 127.0.0.1:\(https) ssl default_server; server_name _; ssl_reject_handshake on; return 404; }")
        }
        for site in sites where site.isEnabled {
            let name = site.host.lowercased()
            let body: String
            if let target = site.proxyPort {
                guard target != http, target != https else {
                    throw Problem(tr("反向代理不能指向当前 HTTP 服务。", "A reverse proxy cannot point to its own HTTP service."))
                }
                body = proxy(port: target)
            } else if site.php.isEmpty {
                body = try files(site: site, port: nil)
            } else {
                guard let port = phpPorts[site.php], port != http, port != https else {
                    throw Problem(tr("\(name) 的 PHP 服务不存在或端口冲突，请检查站点配置。",
                                     "Check the settings for \(name). Its PHP service is missing or has a port conflict."))
                }
                try checkPort(port)
                body = try files(site: site, port: port)
            }
            var tls = ""
            if site.https {
                let certPath = "certificates/\(name)"
                let folder = runtime.appendingPathComponent(certPath)
                let certificate = folder.appendingPathComponent("cert.pem")
                let key = folder.appendingPathComponent("key.pem")
                let fm = FileManager.default
                let ca = ProcessInfo.processInfo.environment["CAROOT"].flatMap {
                    $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil
                }
                // An existing file can be expired, issued by an old CA, or paired
                // with the wrong private key. Preserve a healthy, already trusted pair.
                let missing = !fm.fileExists(atPath: certificate.path) || !fm.fileExists(atPath: key.path)
                if missing || (mkcert != nil && !SiteTLS.reusable(host: name, runtime: runtime, caRoot: ca)) {
                    guard [folder, certificate, key].allSatisfy({ (try? fm.destinationOfSymbolicLink(atPath: $0.path)) == nil }),
                          folder.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(runtime.resolvingSymlinksInPath().path + "/") else {
                        throw Problem(tr("证书目录或文件不能使用符号链接。", "The certificate directory and files cannot use symlinks."))
                    }
                    guard let mkcert else {
                        throw Problem(tr("请先安装 mkcert，为 \(name) 签发本地证书。",
                                         "Install mkcert to issue a local certificate for \(name)."))
                    }
                    try makeDirectory(folder)
                    commands.append(Command(mkcert, ["-cert-file", certificate.path, "-key-file", key.path, "-ecdsa", name]))
                }
                tls = """
                listen 127.0.0.1:\(https) ssl;
                ssl_certificate \(certPath)/cert.pem;
                ssl_certificate_key \(certPath)/key.pem;
                """
            }
            servers.append("""
            server {
                listen 127.0.0.1:\(http);
                server_name \(name);
                \(tls)
                \(body)
            }
            """)
        }
        // Relative log, PID and temporary paths use the private -p prefix.
        let text = """
        daemon off;
        worker_processes 1;
        pid nginx.pid;
        error_log stderr;
        events { worker_connections 1024; }
        http {
            access_log access.log;
            client_body_temp_path client_temp;
            proxy_temp_path proxy_temp;
            fastcgi_temp_path fastcgi_temp;
            uwsgi_temp_path uwsgi_temp;
            scgi_temp_path scgi_temp;
            server_names_hash_bucket_size 512;
            default_type application/octet-stream;
            types {
                text/html html htm;
                text/css css;
                text/javascript js mjs;
                text/plain txt;
                application/json json map;
                application/xml xml;
                application/wasm wasm;
                application/pdf pdf;
                image/jpeg jpg jpeg;
                image/png png;
                image/gif gif;
                image/svg+xml svg;
                image/webp webp;
                image/avif avif;
                image/x-icon ico;
                font/woff woff;
                font/woff2 woff2;
                font/ttf ttf;
                audio/mpeg mp3;
                video/mp4 mp4;
                video/webm webm;
            }
            map $http_upgrade $connection_upgrade { default upgrade; '' close; }
            \(servers.joined(separator: "\n"))
        }

        """
        try makeDirectory(runtime)
        let config = runtime.appendingPathComponent("nginx.conf")
        try text.write(to: config, atomically: true, encoding: .utf8)
        let binary = prefix.appendingPathComponent("bin/nginx")
        let args = ["-p", runtime.path + "/", "-c", config.path, "-e", "stderr"]
        // Only the initial launch has the helper's descriptors for nginx -t.
        // During a reload the existing master validates before replacing workers.
        if !reloading { commands.append(Command(binary, args + ["-t"])) }
        return LaunchPlan(setup: commands, run: Command(binary, args))
    }

    private static func proxy(port: Int) -> String {
        """
        location / {
            proxy_pass http://127.0.0.1:\(port);
            proxy_http_version 1.1;
            proxy_set_header Host $http_host;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection $connection_upgrade;
        }
        """
    }

    private static func files(site: Site, port: Int?) throws -> String {
        let rules = try SiteRules(site)
        var locations = """
        root "\(site.root)";
        location ~ /\\. { return 404; }
        \(rules.config)
        """
        if let port {
            locations += """

            location ~ \\.php$ {
                try_files $uri =404;
                fastcgi_pass 127.0.0.1:\(port);
                fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
                fastcgi_param SCRIPT_NAME $fastcgi_script_name;
                fastcgi_param QUERY_STRING $query_string;
                fastcgi_param REQUEST_METHOD $request_method;
                fastcgi_param REQUEST_URI $request_uri;
                fastcgi_param CONTENT_TYPE $content_type;
                fastcgi_param CONTENT_LENGTH $content_length;
                fastcgi_param DOCUMENT_URI $document_uri;
                fastcgi_param DOCUMENT_ROOT $document_root;
                fastcgi_param SERVER_PROTOCOL $server_protocol;
                fastcgi_param REQUEST_SCHEME $scheme;
                fastcgi_param HTTPS $https if_not_empty;
                fastcgi_param GATEWAY_INTERFACE CGI/1.1;
                fastcgi_param SERVER_SOFTWARE nginx/$nginx_version;
                fastcgi_param SERVER_NAME $server_name;
                fastcgi_param SERVER_ADDR $server_addr;
                fastcgi_param SERVER_PORT $server_port;
                fastcgi_param REMOTE_ADDR $remote_addr;
                fastcgi_param REMOTE_PORT $remote_port;
                fastcgi_param REDIRECT_STATUS 200;
                fastcgi_param HTTP_PROXY "";
            }
            """
        }
        // Regex locations are matched in order. Only existing lowercase .php scripts
        // may reach FastCGI. Never serve PHP variants or backups as static files.
        return locations + "\nlocation ~* \\.(php|pht|phar|inc) { return 404; }"
    }
}
