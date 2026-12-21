import Foundation
import XCTest
@testable import BrewCore

/// Real virtual hosts on one temporary loopback listener. No DNS or system hosts changes.
final class SiteRulesIntegrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("dbbrew-rules-\(UUID().uuidString)", isDirectory: true)
    private var siteRoot: URL { root.appendingPathComponent("共享 Site", isDirectory: true) }
    private let token = UUID().uuidString

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: siteRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func write(_ name: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: siteRoot.appendingPathComponent(name))
    }

    private func port(excluding used: [Int] = []) throws -> Int {
        for _ in 0..<100 {
            let p = Int.random(in: 20_000...48_000)
            if !used.contains(p), (try? Loopback.check([p])) != nil { return p }
        }
        throw Problem("No free loopback port for site rule test")
    }

    @MainActor
    private func serve(_ sites: [Site], check: (Int) throws -> Void) async throws {
        guard let brew = Brew.detect(), let nginx = brew.installed("nginx") else {
            throw XCTSkip("No local Homebrew Nginx")
        }
        let runner = Runner()
        var web = Instance(engine: .nginx, name: "Test HTTP", port: try port())
        web.sites = sites
        web.tlsPort = try port(excluding: [web.port])
        let php = Instance(engine: .php, name: "Test PHP", port: try port(excluding: web.ports))
        var bindings: [String: Int] = [:]
        do {
            if sites.contains(where: { !$0.php.isEmpty }) {
                guard let prefix = brew.installed("php") else { throw XCTSkip("No local Homebrew PHP") }
                let plan = try Web.fpm(prefix: prefix, runtime: root.appendingPathComponent("php"), port: php.port)
                try await runner.start(php, plan: plan, log: root.appendingPathComponent("php.log"), brew: brew)
                bindings["php"] = php.port
            }
            let plan = try Web.nginx(prefix: nginx, runtime: root.appendingPathComponent("nginx"), sites: sites,
                                     http: web.port, https: web.tlsPort, phpPorts: bindings, mkcert: nil)
            try await runner.start(web, plan: plan, log: root.appendingPathComponent("nginx.log"), brew: brew)
            try check(web.port)
            try await runner.stop(web)
            try await runner.stop(php)
            XCTAssertTrue(runner.active.isEmpty)
            XCTAssertNoThrow(try Loopback.check([web.port] + Array(bindings.values)))
        } catch {
            try? await runner.stop(web)
            try? await runner.stop(php)
            throw error
        }
    }

    private func expect(_ port: Int, _ host: String, _ path: String, body expected: String?,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--silent", "--show-error", "--noproxy", "*", "--max-time", "5",
                          "--header", "Host: \(host)", "--write-out", "%{http_code}",
                          "http://127.0.0.1:\(port)\(path)"]
        let reply = Pipe()
        curl.standardOutput = reply
        try curl.run()
        let data = reply.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        let context = host + path
        XCTAssertEqual(curl.terminationStatus, 0, context, file: file, line: line)
        let code = String(decoding: data.suffix(3), as: UTF8.self)
        let body = String(decoding: data.dropLast(3), as: UTF8.self)
        XCTAssertEqual(code, expected == nil ? "404" : "200", context, file: file, line: line)
        if let expected {
            XCTAssertEqual(body, expected, context, file: file, line: line)
        } else {
            XCTAssertFalse(body.contains(token) || body.contains("<?php"), context, file: file, line: line)
        }
    }

    @MainActor
    func testStaticHomeOrderAndPerDomainRulesProtectPHPSource() async throws {
        try write("index.html", "default-\(token)")
        try write("welcome.html", "welcome-\(token)")
        try write("guide.html", "guide-\(token)")
        for name in ["index.php", "source.PHP", "index.php.bak"] {
            try write(name, "<?php echo '\(token)';")
        }
        var first = Site(host: "first.test", root: siteRoot.path, php: "")
        first.indexFiles = "welcome.html index.html"
        first.rewriteRules = """
        rewrite ^/guide$ /guide.html last;
        try_files $uri $uri/ =404;
        """
        var second = Site(host: "second.test", root: siteRoot.path, php: "")
        second.indexFiles = "absent.html index.html welcome.html"
        try await serve([first, second]) { port in
            try expect(port, first.host, "/", body: "welcome-\(token)")
            try expect(port, second.host, "/", body: "default-\(token)")
            try expect(port, first.host, "/guide", body: "guide-\(token)")
            try expect(port, second.host, "/guide", body: nil)
            for path in ["/index.php", "/source.PHP", "/index.php.bak"] {
                try expect(port, first.host, path, body: nil)
            }
        }
    }

    @MainActor
    func testPHPRewriteQueryAndCustomFallbackStayIndependent() async throws {
        let source = """
        <?php echo '\(token)|', PHP_SAPI, '|', basename(__FILE__), '|',
            ($_GET['id'] ?? '-'), '|', ($_GET['ref'] ?? '-');
        """
        try write("index.php", source)
        try write("router.php", source)
        try write("index.php.bak", source)
        try write("index.html", "static-\(token)")
        var articles = Site(host: "articles.test", root: siteRoot.path, php: "php")
        articles.indexFiles = "index.php index.html"
        articles.rewriteRules = "rewrite ^/article/([0-9]+)$ /index.php?id=$1 last;"
        var router = Site(host: "router.test", root: siteRoot.path, php: "php")
        router.indexFiles = "router.php index.html"
        try await serve([articles, router]) { port in
            try expect(port, articles.host, "/", body: "\(token)|fpm-fcgi|index.php|-|-")
            try expect(port, articles.host, "/article/42?ref=from%20test", body: "\(token)|fpm-fcgi|index.php|42|from test")
            try expect(port, router.host, "/", body: "\(token)|fpm-fcgi|router.php|-|-")
            try expect(port, router.host, "/article/42?ref=other", body: "\(token)|fpm-fcgi|router.php|-|other")
            try expect(port, router.host, "/missing?id=7&ref=a%2Fb", body: "\(token)|fpm-fcgi|router.php|7|a/b")
            try expect(port, router.host, "/index.html", body: "static-\(token)")
            for path in ["/missing.php?id=12", "/index.php.bak", "/router.php/extra"] {
                try expect(port, router.host, path, body: nil)
            }
        }
    }
}
