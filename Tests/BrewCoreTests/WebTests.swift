import XCTest
@testable import BrewCore

final class WebTests: XCTestCase {
    private var folder: URL!
    private var prefix: URL { folder.appendingPathComponent("brew 目录") }
    private var runtime: URL { folder.appendingPathComponent("运行目录 nginx") }
    private var root: URL { folder.appendingPathComponent("项目 public") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let folder { try FileManager.default.removeItem(at: folder) }
    }

    private func site(_ name: String, php: String = "", https: Bool = false) -> Site {
        Site(host: name, root: root.path, php: php, https: https)
    }

    private func plan(_ sites: [Site], ports: [String: Int] = [:], mkcert: URL? = nil) throws -> LaunchPlan {
        try Web.nginx(prefix: prefix, runtime: runtime, sites: sites, http: 8080, https: 8443, phpPorts: ports, mkcert: mkcert)
    }

    private func conf() throws -> String {
        try String(contentsOf: runtime.appendingPathComponent("nginx.conf"), encoding: .utf8)
    }

    func testRejectBadRootsDomainsAndPHP() throws {
        try Web.validate([site("api.shop.test", php: "php@8.3"), site("LOCAL-shop.example", php: "php")])
        XCTAssertThrowsError(try Web.validate([site("API.test"), site("api.test")]))
        for host in ["", "-x.test", "localhost:80", "127.0.0.1", "shop..test", "x.test:80", "foo./", "*.test",
                     "http://hello/", "hello/", "localhost.", "123", "hello_", "-hello", "hello-",
                     "a.test;", "a\nb", "a b", "$host", String(repeating: "z", count: 64) + ".test"] {
            XCTAssertThrowsError(try Web.validate([site(host)]), host)
        }
        for name in ["a\";return 200;", "$host", "bad\nroot", "a\\"] {
            let path = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            XCTAssertThrowsError(try Web.validate([Site(host: "a.test", root: path.path, php: "")]))
        }
        XCTAssertThrowsError(try Web.validate([Site(host: "a.test", root: "relative", php: "")]))
        XCTAssertThrowsError(try Web.validate([site("a.test", php: "php@8.3\n")]))
    }

    func testLocalhostAndSingleLabelSitesSurviveReopenAsDistinctVirtualHosts() throws {
        var web = Instance(engine: .nginx, name: "Nginx", port: 80)
        web.sites = [site("LocalHost"), site("Hello")]
        try Workspace(instances: [web]).save(to: folder)
        let sites = try XCTUnwrap(Workspace.load(from: folder).services.first?.sites)
        XCTAssertEqual(sites, web.sites)
        _ = try plan(sites)
        let text = try conf()
        XCTAssertTrue(text.contains("server_name localhost;"))
        XCTAssertTrue(text.contains("server_name hello;"))
        XCTAssertThrowsError(try Web.validate(sites + [site("localhost")]))
        XCTAssertThrowsError(try Web.validate(sites + [site("HELLO")]))
    }

    func testHostsAreIdempotentPreserveOtherLinesAndSupportSharedNames() throws {
        let original = "# 手动记录\r\n127.0.0.1 localhost  # old.test\r\n::1 localhost\r\n"
        let sites = [site("Z.test"), site("api.test"), site("z.TEST")]
        let merged = try Web.hosts(existing: original, sites: sites)
        XCTAssertTrue(merged.hasPrefix(original))
        XCTAssertTrue(merged.hasSuffix("\r\n"))
        XCTAssertEqual(merged.components(separatedBy: "127.0.0.1\tz.test").count, 2)
        XCTAssertEqual(try Web.hosts(existing: merged, sites: sites), merged)
        let suffix = "# keep me\n127.0.0.1 another.test"
        let replaced = try Web.hosts(existing: merged + suffix, sites: [site("shop.test")])
        XCTAssertFalse(replaced.contains("api.test"))
        XCTAssertTrue(replaced.contains("127.0.0.1\tshop.test"))
        XCTAssertEqual(try Web.hosts(existing: replaced, sites: []), original + suffix)
        XCTAssertEqual(try Web.hosts(existing: original, sites: []), original)
        let unterminated = try Web.hosts(existing: suffix, sites: sites)
        XCTAssertEqual(try Web.hosts(existing: unterminated, sites: []), suffix)
    }

    func testHostsRejectConflictAndCorruptMarkers() throws {
        let sites = [site("app.test")]
        for conflict in ["127.0.0.1 app.test", "::1 alias APP.Test. # local", "192.0.2.1\tapp.test"] {
            XCTAssertThrowsError(try Web.hosts(existing: conflict, sites: sites))
        }
        let block = try Web.hosts(existing: "", sites: sites)
        let lines = block.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        for broken in [block + block, String(lines.first!), String(lines.last!),
                       block.replacingOccurrences(of: "127.0.0.1", with: "10.0.0.1"),
                       block.replacingOccurrences(of: "127.0.0.1", with: "# notes\n127.0.0.1")] {
            XCTAssertThrowsError(try Web.hosts(existing: broken, sites: []))
        }
    }

    func testNginxIsPrivateWithSafeFallbackAndStaticProtection() throws {
        let plan = try plan([site("Static.test")])
        let text = try conf()
        XCTAssertEqual(plan.run.executable, prefix.appendingPathComponent("bin/nginx"))
        XCTAssertEqual(plan.setup.count, 1)
        XCTAssertEqual(plan.setup.first?.arguments, plan.run.arguments + ["-t"])
        XCTAssertTrue(plan.run.arguments.contains(runtime.appendingPathComponent("nginx.conf").path))
        XCTAssertTrue(text.contains("daemon off;"))
        XCTAssertTrue(text.contains("listen 127.0.0.1:8080 default_server; server_name _; return 404;"))
        XCTAssertTrue(text.contains("root \"\(root.path)\";"))
        XCTAssertTrue(text.contains("server_name static.test;"))
        XCTAssertTrue(text.contains("location ~* \\.(php"))
        XCTAssertTrue(text.contains("location ~ /\\. { return 404; }"))
        XCTAssertFalse(text.contains("fastcgi_pass"))
        XCTAssertFalse(text.contains("8443"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.path))
    }

    func testStoppedSitesReserveListenersButSkipCertificatesPHPProxyAndOfflineRoot() throws {
        let disabled = [
            Site(host: "stopped.test", root: root.appendingPathComponent("offline").path,
                 php: "php@8.5.12", https: true, isEnabled: false),
            Site(host: "proxy.test", root: "", php: "", proxyPort: 5300, isEnabled: false)
        ]
        let prepared = try plan(disabled, mkcert: prefix.appendingPathComponent("bin/mkcert"))
        XCTAssertEqual(prepared.setup.count, 1)
        let config = try conf()
        for pattern in ["stopped.test", "proxy.test", "fastcgi_pass", "proxy_pass", "ssl_certificate "] {
            XCTAssertFalse(config.contains(pattern))
        }
        XCTAssertTrue(config.contains("listen 127.0.0.1:8443 ssl default_server;"))
        XCTAssertTrue(config.contains("ssl_reject_handshake on;"))
        var web = Instance(engine: .nginx, name: "Test", port: 8080, tlsPort: 8443)
        web.sites = disabled
        XCTAssertEqual(web.listeningPorts, [8080, 8443])
        XCTAssertEqual(Workspace(instances: [web]).requiredFormulas, ["nginx"])
        XCTAssertThrowsError(try Web.validate(disabled + [site("STOPPED.test")]))
    }

    func testTwoPHPBackendsAndProxyAreDistinct() throws {
        let keyA = UUID().uuidString, keyB = UUID().uuidString
        let proxy = Site(host: "dev.test", root: "", php: "", proxyPort: 5173)
        _ = try plan([site("a.test", php: keyA), site("b.test", php: keyB), proxy],
                     ports: [keyA: 9011, keyB: 9012])
        let text = try conf()
        XCTAssertTrue(text.contains("fastcgi_pass 127.0.0.1:9011;"))
        XCTAssertTrue(text.contains("fastcgi_pass 127.0.0.1:9012;"))
        XCTAssertTrue(text.contains("try_files $uri =404;"))
        XCTAssertTrue(text.contains("fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;"))
        XCTAssertTrue(text.contains("proxy_pass http://127.0.0.1:5173;"))
        XCTAssertTrue(text.contains("proxy_set_header Upgrade $http_upgrade;"))
    }

    func testTLSOnlyMintsMissingCertificatesBeforeNginxTest() throws {
        let sites = [site("secure.test", https: true), site("plain.test")]
        XCTAssertThrowsError(try plan(sites))
        let mkcert = prefix.appendingPathComponent("bin/mkcert")
        let commands = try plan(sites, mkcert: mkcert).setup
        XCTAssertEqual(commands.count, 2)
        let sign = try XCTUnwrap(commands.first)
        XCTAssertEqual(sign.executable, mkcert)
        XCTAssertTrue(sign.arguments.contains("-ecdsa"))
        let existing = ["PATH": "/usr/local/bin:/usr/bin", "CAROOT": "/tmp/test-ca"]
        let env = sign.serviceEnvironment(existing)
        XCTAssertEqual(env["CAROOT"], existing["CAROOT"])
        XCTAssertFalse(env["PATH"]!.contains("/usr/local"))
        XCTAssertEqual(env["TRUST_STORES"], "system")
        XCTAssertEqual(Command(mkcert, ["-install"]).serviceEnvironment(existing), existing)
        XCTAssertEqual(sign.arguments.last, "secure.test")
        XCTAssertFalse(sign.arguments.contains("-install"))
        XCTAssertEqual(commands.last?.arguments.last, "-t")
        let text = try conf()
        XCTAssertTrue(text.contains("ssl_reject_handshake on;"))
        XCTAssertTrue(text.contains("listen 127.0.0.1:8443 ssl;"))
        for index in [1, 3] {
            let url = URL(fileURLWithPath: sign.arguments[index])
            XCTAssertTrue(url.path.hasPrefix(runtime.path + "/"))
            try Data("test".utf8).write(to: url)
        }
        let repair = try plan(sites, mkcert: mkcert)
        XCTAssertEqual(repair.setup.first?.executable, mkcert)
        XCTAssertEqual(repair.setup.last?.arguments.last, "-t")
    }

    func testInvalidPortsAndMissingPHPFailClosed() throws {
        for port in [0, 65536, 8080, 8443] {
            XCTAssertThrowsError(try plan([Site(host: "app.test", root: "", php: "", proxyPort: port)]))
            XCTAssertThrowsError(try plan([site("app.test", php: "php")], ports: ["php": port]))
        }
        XCTAssertThrowsError(try plan([site("app.test", php: "php")]))
        XCTAssertThrowsError(try Web.nginx(prefix: prefix, runtime: runtime, sites: [], http: 80, https: 80, phpPorts: [:], mkcert: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.path))
    }

    func testFPMUsesOnlyAppConfigAndLoopback() throws {
        XCTAssertThrowsError(try Web.fpm(prefix: prefix, runtime: runtime, port: -1))
        let plan = try Web.fpm(prefix: prefix, runtime: runtime, port: 9102)
        XCTAssertEqual(plan.run.executable, prefix.appendingPathComponent("sbin/php-fpm"))
        let config = runtime.appendingPathComponent("php-fpm.conf")
        XCTAssertEqual(plan.run.arguments, ["-p", runtime.path, "-y", config.path, "-F"])
        XCTAssertEqual(plan.setup.first?.arguments.last, "-t")
        let text = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(text.contains("listen = 127.0.0.1:9102"))
        XCTAssertTrue(text.contains("listen.allowed_clients = 127.0.0.1"))
        XCTAssertTrue(text.contains("security.limit_extensions = .php"))
        XCTAssertFalse(text.contains("include"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefix.path))
    }
}
