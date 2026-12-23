import BrewCore
import Foundation
import XCTest
@testable import DBBrewServer

/// Runs real PHP and Nginx under a disposable application root. Only the
/// explicitly enabled PECL tests need a network connection or build tools.
final class PHPApplyTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("DB Brew PHP \(UUID())", isDirectory: true)

    private struct Page: Decodable, Equatable {
        let version: String
        let ini: String
        let limit: String
        let modules: [String: String]
    }

    private func page(_ web: Instance, site index: Int = 0) throws -> Page {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"]
        curl.arguments = ["-q", "--fail", "--silent", "--noproxy", "*", "--max-time", "5",
                          "--header", "Host: " + web.sites[index].host, "http://127.0.0.1:\(web.port)/index.php"]
        let pipe = Pipe()
        curl.standardOutput = pipe
        try curl.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        curl.waitUntilExit()
        guard curl.terminationStatus == 0, let page = try? JSONDecoder().decode(Page.self, from: data) else {
            throw Problem("Unexpected PHP response on \(web.sites[index].host): \(String(decoding: data.prefix(500), as: UTF8.self))")
        }
        return page
    }

    private func pid(_ file: URL) throws -> Int {
        let value = try String(contentsOf: file).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(Int(value))
    }

    private func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private func fpm(_ php: PHPVersion) throws -> Int {
        let rack = php.prefix.deletingLastPathComponent().lastPathComponent
        return try pid(root.appendingPathComponent("Run/PHP/\(rack)/\(php.prefix.lastPathComponent)/php-fpm.pid"))
    }

    private func freePort(excluding other: Int = 0) throws -> Int {
        for _ in 0..<100 {
            let port = Int.random(in: 20_000...48_000)
            if port != other, (try? Loopback.check([port])) != nil { return port }
        }
        throw Problem("No free loopback port")
    }

    @MainActor
    private func idle(_ store: Store) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
        XCTAssertFalse(store.showPortPrompt)
        if let error = store.problem { throw Problem(error) }
    }

    @MainActor
    private func exercise(live: Bool = false,
                          run: @MainActor (Store, Instance, PHPVersion, PHPVersion?) async throws -> Void) async throws {
        if live, ProcessInfo.processInfo.environment["DBBREW_PECL_LIVE"] != "1" {
            throw XCTSkip("Set DBBREW_PECL_LIVE=1 for PECL download and compilation")
        }
        guard Brew.detect()?.installed("nginx") != nil else { throw XCTSkip("No local Homebrew Nginx") }
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply() }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let store = Store(root: root)
        defer { if store.runner.active.isEmpty { try? fm.removeItem(at: root) } }
        store.hostsWriter = { _ in XCTFail("Temporary websites must not write hosts") }
        store.portState = .direct
        let versions = store.installedPHP
        let target = versions.first { $0.version == "8.5.12" }
        if live && target == nil { throw XCTSkip("PHP 8.5.12 required for live PECL tests") }
        guard let php = target ?? versions.first else { throw XCTSkip("No local Homebrew PHP") }
        let other = versions.first { $0.version != php.version }
        if !live && other == nil { throw XCTSkip("Two local PHP versions required") }
        let folder = root.appendingPathComponent("site")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let code = """
        <?php
        $modules = [];
        foreach (['apcu', 'xdebug', 'redis', 'igbinary', 'yaml', 'memcached', 'imagick', 'swoole', 'shmop', 'sysvsem', 'sysvmsg', 'sysvshm'] as $name) {
            $modules[$name] = extension_loaded($name) ? (string)phpversion($name) : '';
        }
        $modules['memcached-sasl'] = defined('Memcached::HAVE_SASL') && Memcached::HAVE_SASL ? 'yes' : 'no';
        if (extension_loaded('imagick')) {
            foreach (['png', 'jpeg', 'webp', 'gif'] as $format) {
                $image = new Imagick();
                $image->newImage(5, 4, 'red', $format);
                $image->resizeImage(3, 2, Imagick::FILTER_LANCZOS, 1);
                $decoded = new Imagick();
                $decoded->readImageBlob($image->getImageBlob());
                $modules['imagick-'.$format] = $decoded->getImageWidth().'x'.$decoded->getImageHeight();
            }
        }
        echo json_encode(['version'=>PHP_VERSION, 'ini'=>php_ini_loaded_file(),
                          'limit'=>ini_get('memory_limit'), 'modules'=>$modules]);
        """
        try Data(code.utf8).write(to: folder.appendingPathComponent("index.php"))
        var web = Instance(engine: .nginx, name: "PHP test", port: try freePort())
        web.tlsPort = try freePort(excluding: web.port)
        web.sites = [Site(host: "target.test", root: folder.path, php: php.formula)]
        if let other { web.sites.append(Site(host: "other.test", root: folder.path, php: other.formula)) }
        try store.save(Workspace(instances: [web]))
        do {
            store.start(web)
            try await idle(store)
            XCTAssertEqual(try page(web).version, php.version)
            try await run(store, web, php, other)
            try await store.shutdown()
            XCTAssertTrue(store.runner.active.isEmpty)
        } catch {
            if live { print(Log.tail(PHPProfile(root: root, prefix: php.prefix).log, bytes: 1800)) }
            try await Task { @MainActor in
                while store.busy != nil { try await Task.sleep(nanoseconds: 25_000_000) }
                try await store.shutdown()
            }.value
            throw error
        }
    }

    @MainActor
    func testSavingINIRestartsOnlySelectedPHP() async throws {
        try await exercise { store, web, php, peer in
            let other = try XCTUnwrap(peer)
            let master = store.runtime(web).appendingPathComponent("nginx.pid")
            let nginx = try pid(master)
            let selectedPID = try fpm(php), otherPID = try fpm(other)
            let before = try page(web), unchanged = try page(web, site: 1)
            let profile = PHPProfile(root: root, prefix: php.prefix)
            let original = try await profile.load()
            XCTAssertEqual(resolved(before.ini), resolved(profile.ini.path))
            XCTAssertEqual(unchanged.version, other.version)
            XCTAssertNotEqual(resolved(before.ini), resolved(unchanged.ini))
            let limit = before.limit == "171M" ? "172M" : "171M"
            let changed = original + "\n[PHP]\nmemory_limit = \(limit)\n"
            try await store.savePHPIni(changed, replacing: original, for: php)
            let newPID = try fpm(php)
            XCTAssertNotEqual(newPID, selectedPID)
            XCTAssertEqual(try page(web).limit, limit)
            XCTAssertEqual(try page(web, site: 1), unchanged)
            XCTAssertEqual(try fpm(other), otherPID)
            XCTAssertEqual(try pid(master), nginx)

            // Both stale editor contents and an unloadable extension must
            // fail without disturbing the current config or the current FPM.
            for (text, old) in [(original + "\nmemory_limit = 193M\n", original),
                                (changed + "extension=\"\(root.path)/missing.so\"\n", changed)] {
                do {
                    try await store.savePHPIni(text, replacing: old, for: php)
                    XCTFail("Unexpectedly accepted rejected php.ini")
                } catch { store.problem = nil }
                XCTAssertEqual(try String(contentsOf: profile.ini), changed)
                XCTAssertEqual(try page(web).limit, limit)
                XCTAssertEqual(try fpm(php), newPID)
                XCTAssertEqual(try fpm(other), otherPID)
                XCTAssertEqual(try pid(master), nginx)
            }
            store.stop(web)
            try await idle(store)
            try await store.savePHPIni(original, replacing: changed, for: php)
            XCTAssertTrue(store.runner.active.isEmpty)
            XCTAssertEqual(try String(contentsOf: profile.ini), original)
        }
    }

    @MainActor
    private func checkExtension(_ package: String, version: String) async throws {
        try await exercise(live: true) { store, web, php, other in
            let profile = PHPProfile(root: root, prefix: php.prefix)
            let master = store.runtime(web).appendingPathComponent("nginx.pid")
            let nginx = try pid(master)
            let otherPID = try other.map { try fpm($0) }
            var previousPID = try fpm(php)
            let name = package.lowercased()
            let initial = try await profile.inventory()
            guard !initial.modules.keys.contains(where: { $0.lowercased() == name }) else {
                throw XCTSkip("\(package) is already loaded by the system configuration")
            }
            let brew = try XCTUnwrap(store.brew)
            let catalog = PECLCatalog(network: brew.network)
            let releases = try await catalog.releases(for: package, phpVersion: php.version)
            let stable = releases.filter { $0.stability.lowercased() == "stable" }
            let fallback = name == "xdebug" ? stable.first : nil
            let release = try XCTUnwrap(stable.first { $0.version == version } ?? fallback)
            try await store.installPECL(release, options: [], for: php)
            for step in 0..<3 {
                let enabled = step != 1
                if step != 0 { try await store.setPECL(package, enabled: enabled, for: php) }
                let inventory = try await profile.inventory()
                let module = inventory.modules.first { $0.key.lowercased() == name }
                XCTAssertEqual(module?.value, enabled ? release.version : nil)
                if name == "xdebug" {
                    XCTAssertEqual(inventory.zend.contains { $0.lowercased() == name }, enabled)
                }
                let current = try page(web)
                XCTAssertEqual(resolved(current.ini), resolved(inventory.file))
                XCTAssertEqual(current.modules[name], enabled ? release.version : "")
                let text = try await profile.load()
                let entries = PECLConfiguration(text).entries.filter { $0.id == name }
                XCTAssertEqual(entries.count, 1)
                XCTAssertEqual(entries.first?.version, release.version)
                XCTAssertEqual(entries.first?.enabled, enabled)
                XCTAssertEqual(entries.first?.files.count, 1)
                let nextPID = try fpm(php)
                XCTAssertNotEqual(previousPID, nextPID)
                previousPID = nextPID
                XCTAssertEqual(try pid(master), nginx)
                if let other { XCTAssertEqual(try fpm(other), otherPID) }
            }
            print("PASS \(release.id) in PHP \(php.version), CLI and FPM on/off/on")
        }
    }

    @MainActor
    func testLiveMemcachedWithPrivateLibrary() async throws {
        guard let directory = ProcessInfo.processInfo.environment["DBBREW_TEST_LIBMEMCACHED"] else {
            throw XCTSkip("Provide a temporary libmemcached prefix to exercise the actual memcached build")
        }
        try await exercise(live: true) { store, web, php, _ in
            let brew = try XCTUnwrap(store.brew)
            let profile = store.profile(for: php)
            let release = PECLRelease(package: "memcached", version: "3.4.0", stability: "stable")
            let flags = ["--with-libmemcached-dir=" + directory]
            let plan = try await PECLPlan.resolve(release, options: flags, profile: profile, brew: brew)
            guard plan.brewInstalls.isEmpty else { throw XCTSkip("Requires existing build tools and SDK libraries") }
            try await store.installPECL(release, options: flags, for: php, approved: plan)
            let cli = try await profile.inventory()
            let site = try page(web)
            XCTAssertEqual(cli.modules["memcached"], release.version)
            XCTAssertEqual(site.modules["memcached"], release.version)
            XCTAssertEqual(site.modules["memcached-sasl"], "yes")
        }
    }

    @MainActor
    func testLiveBundledIPCModulesInSecondPHP() async throws {
        guard ProcessInfo.processInfo.environment["DBBREW_TEST_BUNDLED"] == "1" else {
            throw XCTSkip("Set DBBREW_TEST_BUNDLED=1 to build the four bundled IPC extensions")
        }
        try await exercise { store, web, php, peer in
            let other = try XCTUnwrap(peer)
            let profile = store.profile(for: other)
            let before = try page(web)
            let primaryPID = try fpm(php)
            let ipc = ["shmop", "sysvsem", "sysvshm", "sysvmsg"]
            let loaded = try await profile.inventory()
            guard ipc.allSatisfy({ loaded.modules[$0] == nil }) else { throw XCTSkip("IPC modules already present") }
            try await store.installBundled(ipc, version: other.version, for: other)
            let site = try page(web, site: 1)
            let ini = try await profile.load()
            let managed = PECLConfiguration(ini).entries
            for name in ipc {
                XCTAssertEqual(site.modules[name], other.version)
                XCTAssertTrue(managed.contains { $0.id == name && $0.enabled })
            }
            do {
                try await store.installBundled(["shmop"], version: other.version, for: other)
                XCTFail("An already loaded module was accepted for rebuilding")
            } catch is Problem {}
            let after = try await profile.load()
            XCTAssertEqual(ini, after)
            try await store.setPECL("shmop", enabled: false, for: other)
            XCTAssertEqual(try page(web, site: 1).modules["shmop"], "")
            XCTAssertEqual(try fpm(php), primaryPID)
            XCTAssertEqual(try page(web), before)
            print("PASS bundled extension install and toggle", other.title)
        }
    }

    @MainActor
    func testLiveImagickWithPrivateLibrary() async throws {
        guard let directory = ProcessInfo.processInfo.environment["DBBREW_TEST_IMAGEMAGICK"] else {
            throw XCTSkip("Provide a temporary ImageMagick prefix to test Imagick")
        }
        try await exercise(live: true) { store, web, php, _ in
            let brew = try XCTUnwrap(store.brew)
            let profile = store.profile(for: php)
            let release = PECLRelease(package: "imagick", version: "3.8.1", stability: "stable")
            let flags = ["--with-imagick=" + directory]
            let plan = try await PECLPlan.resolve(release, options: flags, profile: profile, brew: brew)
            guard plan.brewInstalls.isEmpty else { throw XCTSkip("Requires existing build tools and ImageMagick") }
            try await store.installPECL(release, options: flags, for: php, approved: plan)
            let cli = try await profile.inventory()
            let site = try page(web)
            XCTAssertEqual(cli.modules["imagick"], release.version)
            XCTAssertEqual(site.modules["imagick"], release.version)
            for format in ["png", "jpeg", "webp", "gif"] {
                XCTAssertEqual(site.modules["imagick-" + format], "3x2", format)
            }
        }
    }

    @MainActor
    func testLiveSwooleDefaultInstall() async throws {
        guard ProcessInfo.processInfo.environment["DBBREW_TEST_SWOOLE_LIVE"] == "1" else {
            throw XCTSkip("Set DBBREW_TEST_SWOOLE_LIVE=1 to test the default Swoole installation")
        }
        try await exercise(live: true) { store, web, php, _ in
            let brew = try XCTUnwrap(store.brew)
            let profile = store.profile(for: php)
            let release = PECLRelease(package: "swoole", version: "6.3.2", stability: "stable")
            let plan = try await PECLPlan.resolve(release, options: [], profile: profile, brew: brew)
            guard plan.brewInstalls.isEmpty else { throw XCTSkip("Requires existing build tools") }
            try await store.installPECL(release, options: [], for: php, approved: plan)
            let cli = try await profile.inventory()
            XCTAssertEqual(cli.modules["swoole"], release.version)
            XCTAssertEqual(try page(web).modules["swoole"], release.version)
        }
    }

    @MainActor
    func testLiveYAMLWithPrivateLibrary() async throws {
        guard let directory = ProcessInfo.processInfo.environment["DBBREW_TEST_LIBYAML"] else {
            throw XCTSkip("Provide a temporary libyaml prefix to exercise the actual YAML build")
        }
        try await exercise(live: true) { store, web, php, _ in
            let brew = try XCTUnwrap(store.brew)
            let profile = store.profile(for: php)
            let versions = try await PECLCatalog(network: brew.network).releases(for: "yaml", phpVersion: php.version)
            let yaml = try XCTUnwrap(versions.first { $0.stability == "stable" })
            let flags = ["--with-yaml=" + directory]
            let plan = try await PECLPlan.resolve(yaml, options: flags, profile: profile, brew: brew)
            guard plan.brewInstalls.isEmpty else { throw XCTSkip("Test requires existing build tools") }
            XCTAssertTrue(plan.reusedLibraries.contains { $0.hasPrefix("libyaml ") })
            try await store.installPECL(yaml, options: flags, for: php, approved: plan)
            let cli = try await profile.inventory()
            XCTAssertEqual(try page(web).modules["yaml"], yaml.version)
            XCTAssertEqual(cli.modules["yaml"], yaml.version)
            print("PASS \(yaml.id) using isolated libyaml, loaded on both CLI and site")
        }
    }

    @MainActor
    func testLiveRedisWithPECLAndBrewDependencies() async throws {
        guard ProcessInfo.processInfo.environment["DBBREW_PECL_DEPS"] == "1" else {
            throw XCTSkip("Set DBBREW_PECL_DEPS=1 for Redis plus igbinary")
        }
        try await exercise(live: true) { store, web, php, _ in
            let brew = try XCTUnwrap(store.brew)
            let profile = store.profile(for: php)
            let catalog = PECLCatalog(network: brew.network)
            let versions = try await catalog.releases(for: "redis", phpVersion: php.version)
            let redis = try XCTUnwrap(versions.first { $0.version == "6.3.0" })
            let options = ["--enable-redis-igbinary", "--enable-redis-zstd"]
            let plan = try await PECLPlan.resolve(redis, options: options, profile: profile, brew: brew)
            guard plan.brewInstalls.isEmpty else { throw XCTSkip("Test requires existing autoconf, pkgconf and zstd") }
            XCTAssertTrue(plan.reusedLibraries.contains { $0.hasPrefix("zstd ") })
            XCTAssertTrue(plan.additionalReleases.contains { $0.package.lowercased() == "igbinary" })
            let initial = try await profile.load()
            let fpmPID = try fpm(php)
            do {
                try await store.installPECL(redis, options: options, for: php)
                XCTFail("Missing dependency approval should block installation")
            } catch {
                let current = try await profile.load()
                XCTAssertEqual(current, initial)
                XCTAssertEqual(try fpm(php), fpmPID)
            }
            try await store.installPECL(redis, options: options, for: php, approved: plan)
            let cli = try await profile.inventory()
            let site = try page(web)
            XCTAssertEqual(site.modules["redis"], redis.version)
            XCTAssertEqual(cli.modules["redis"], redis.version)
            XCTAssertFalse((site.modules["igbinary"] ?? "").isEmpty)
            XCTAssertEqual(site.modules["igbinary"], cli.modules["igbinary"])
            XCTAssertNotEqual(try fpm(php), fpmPID)
            print("PASS redis + igbinary + zstd", plan.reusedLibraries, site.modules)
        }
    }

    @MainActor
    func testLiveAPCuInstallAndSwitch() async throws {
        try await checkExtension("APCu", version: "5.1.28")
    }

    @MainActor
    func testLiveXdebugInstallAndSwitch() async throws {
        try await checkExtension("xdebug", version: "3.5.3")
    }
}
