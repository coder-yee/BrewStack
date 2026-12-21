import BrewCore
import Foundation
import XCTest
@testable import DBBrewServer

/// Run only against installed kegs. All config, PIDs, logs and sites belong to this test.
final class PHP74IntegrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("DB Brew PHP 74 \(UUID())", isDirectory: true)
    private let required: Set<String> = ["json", "openssl", "curl", "mbstring", "mysqli", "pdo_mysql",
                                         "sqlite3", "pdo_sqlite", "zlib", "sockets"]

    private struct Page: Decodable, Equatable {
        let version: String
        let sapi: String
        let ini: String
        let limit: String
        let modules: Set<String>
    }

    private func freePort(excluding other: Int = 0) throws -> Int {
        for _ in 0..<100 {
            let port = Int.random(in: 20_000...48_000)
            if port != other, (try? Loopback.check([port])) != nil { return port }
        }
        throw Problem("No free loopback port")
    }

    private func checkOpenSSL(_ profile: PHPProfile) throws {
        // Keep key material in memory and OpenSSL's config and random seed under the test root.
        let config = root.appendingPathComponent("openssl.cnf")
        try Data("[req]\ndistinguished_name = dn\ndefault_md = sha256\n[dn]\nCN = localhost\n".utf8)
            .write(to: config, options: .withoutOverwriting)
        let script = """
        function check_result($ok, $step) {
            if (!$ok) { fwrite(STDERR, $step); exit(1); }
        }
        check_result(PHP_VERSION === '7.4.33' && PHP_SAPI === 'cli', 'Unexpected PHP CLI');
        check_result(strpos(OPENSSL_VERSION_TEXT, 'OpenSSL 3.') === 0, OPENSSL_VERSION_TEXT);
        $message = random_bytes(64);
        $key = random_bytes(32);
        $iv = random_bytes(12);
        $cipher = 'aes-256-gcm';
        $encrypted = openssl_encrypt($message, $cipher, $key, OPENSSL_RAW_DATA, $iv, $tag);
        check_result($encrypted !== false && strlen($tag) === 16, 'AES-GCM encryption');
        check_result(openssl_decrypt($encrypted, $cipher, $key, OPENSSL_RAW_DATA, $iv, $tag) === $message,
                     'AES-GCM decryption');
        $tag[0] = chr(ord($tag[0]) ^ 1);
        check_result(openssl_decrypt($encrypted, $cipher, $key, OPENSSL_RAW_DATA, $iv, $tag) === false,
                     'AES-GCM accepted a modified tag');

        $rsa = openssl_pkey_new(['config'=>getenv('OPENSSL_CONF'), 'private_key_type'=>OPENSSL_KEYTYPE_RSA,
                                 'private_key_bits'=>2048]);
        check_result($rsa !== false, 'RSA key generation');
        $public = openssl_pkey_get_details($rsa)['key'];
        check_result(openssl_sign($message, $signature, $rsa, OPENSSL_ALGO_SHA256), 'RSA signing');
        check_result(openssl_verify($message, $signature, $public, OPENSSL_ALGO_SHA256) === 1, 'RSA verification');
        check_result(openssl_verify($message . 'x', $signature, $public, OPENSSL_ALGO_SHA256) === 0,
                     'RSA accepted a modified message');
        echo OPENSSL_VERSION_TEXT;
        """
        let process = Process()
        process.executableURL = profile.prefix.appendingPathComponent("bin/php")
        process.currentDirectoryURL = root
        process.environment = ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin",
                               "OPENSSL_CONF": config.path, "RANDFILE": root.appendingPathComponent(".rnd").path]
        process.arguments = ["-c", profile.ini.path, "-d", "zend.exception_ignore_args=1", "-r", script]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, result)
        XCTAssertTrue(result.hasPrefix("OpenSSL 3."), result)
    }

    private func page(_ web: Instance, site: Int, php: PHPVersion) throws -> Page {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--fail", "--silent", "--show-error", "--noproxy", "*", "--max-time", "5",
                          "--header", "Host: " + web.sites[site].host, "http://127.0.0.1:\(web.port)/index.php"]
        let output = Pipe()
        curl.standardOutput = output
        try curl.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0 else { throw Problem("Request failed for \(web.sites[site].host)") }
        let page = try JSONDecoder().decode(Page.self, from: data)
        XCTAssertEqual(page.sapi, "fpm-fcgi")
        XCTAssertEqual(page.version, php.version)
        XCTAssertEqual(URL(fileURLWithPath: page.ini).resolvingSymlinksInPath().path,
                       PHPProfile(root: root, prefix: php.prefix).ini.path)
        if php.version == "7.4.33" {
            XCTAssertTrue(required.isSubset(of: page.modules), "FPM missing \(required.subtracting(page.modules))")
        }
        return page
    }

    private func fpmPID(_ php: PHPVersion) throws -> Int {
        let rack = php.prefix.deletingLastPathComponent().lastPathComponent
        let file = root.appendingPathComponent("Run/PHP/\(rack)/\(php.prefix.lastPathComponent)/php-fpm.pid")
        let value = try String(contentsOf: file).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(Int(value))
    }

    @MainActor
    private func idle(_ store: Store) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertFalse(store.showPortPrompt)
        if let problem = store.problem { throw Problem(problem) }
    }

    @MainActor
    func testPHP7433CLIAndSitesAlongsidePHP8() async throws {
        let formula = "php@7.4.33"
        let fm = FileManager.default
        guard let brew = Brew.detect() else { throw XCTSkip("No local Homebrew") }
        guard let prefix = brew.installed(formula) else {
            let receipt = brew.prefix.appendingPathComponent("Cellar/dbbrew-php@7.4.33/7.4.33/INSTALL_RECEIPT.json")
            if fm.fileExists(atPath: receipt.path) {
                XCTFail("Homebrew installed PHP 7.4.33 but DB Brew did not recognize it")
                return
            }
            throw XCTSkip("No local Homebrew PHP 7.4.33")
        }
        guard prefix.deletingLastPathComponent().lastPathComponent == "dbbrew-php@7.4.33" else {
            throw XCTSkip("Requires the DB Brew build of PHP 7.4.33")
        }
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let store = Store(root: root, detectBrew: { brew })
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        store.portState = .direct
        store.hostsWriter = { _ in XCTFail("Loopback tests must not write hosts") }
        let php = try XCTUnwrap(store.installedSelection(for: formula))
        XCTAssertEqual(php.prefix, prefix)
        XCTAssertEqual(php.version, "7.4.33")
        XCTAssertEqual(php.formula, formula)
        for tool in ["bin/phpize", "bin/php-config"] {
            XCTAssertTrue(fm.isExecutableFile(atPath: prefix.appendingPathComponent(tool).path), tool)
        }
        XCTAssertTrue(fm.isReadableFile(atPath: prefix.appendingPathComponent("include/php/main/php.h").path))

        // inventory() executes this keg's bin/php with the profile's explicit -c path.
        let profile = store.profile(for: php)
        let cli = try await profile.inventory()
        XCTAssertEqual(cli.version, "7.4.33")
        XCTAssertEqual(URL(fileURLWithPath: cli.file).resolvingSymlinksInPath().path, profile.ini.path)
        let modules = Set(cli.modules.keys.map { $0.lowercased() })
        XCTAssertTrue(required.isSubset(of: modules), "CLI missing \(required.subtracting(modules))")
        try checkOpenSSL(profile)
        guard let peer = store.installedPHP.first(where: { $0.version.hasPrefix("8.") }),
              brew.installed("nginx") != nil else { throw XCTSkip("Dual-site test requires PHP 8 and Nginx") }
        let folder = root.appendingPathComponent("site")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let script = """
        <?php
        echo json_encode(['version'=>PHP_VERSION, 'sapi'=>PHP_SAPI, 'ini'=>php_ini_loaded_file(),
                          'limit'=>ini_get('memory_limit'), 'modules'=>array_map('strtolower', get_loaded_extensions())]);
        """
        try Data(script.utf8).write(to: folder.appendingPathComponent("index.php"))
        var web = Instance(engine: .nginx, name: "PHP 7 and 8", port: try freePort())
        web.tlsPort = try freePort(excluding: web.port)
        web.sites = [Site(host: "php74.test", root: folder.path, php: formula),
                     Site(host: "php8.test", root: folder.path, php: peer.formula)]
        try store.save(Workspace(instances: [web]))
        do {
            store.start(web)
            try await idle(store)
            let first = try page(web, site: 0, php: php)
            let other = try page(web, site: 1, php: peer)
            XCTAssertNotEqual(first.ini, other.ini)
            let pid = try fpmPID(php), peerPID = try fpmPID(peer)
            XCTAssertNotEqual(pid, peerPID)

            let limit = first.limit == "147M" ? "148M" : "147M"
            let original = try await profile.load()
            let edited = original + "\n[PHP]\nmemory_limit = \(limit)\n"
            try await store.savePHPIni(edited, replacing: original, for: php)
            let restarted = try fpmPID(php)
            XCTAssertNotEqual(restarted, pid)
            XCTAssertEqual(try fpmPID(peer), peerPID)
            let changed = try page(web, site: 0, php: php)
            XCTAssertEqual(changed.limit, limit)
            XCTAssertEqual(try page(web, site: 1, php: peer), other)

            store.restart(web)
            try await idle(store)
            XCTAssertNotEqual(try fpmPID(php), restarted)
            XCTAssertEqual(try page(web, site: 0, php: php), changed)
            XCTAssertEqual(try page(web, site: 1, php: peer), other)
            try await store.shutdown()
            XCTAssertTrue(store.runner.active.isEmpty)
        } catch {
            try await Task { @MainActor in
                while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
                try await store.shutdown()
            }.value
            throw error
        }
    }
}
