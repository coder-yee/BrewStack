import Foundation
import XCTest
@testable import BrewCore

final class PECLBuildTests: XCTestCase {
    private let phpConfig = URL(fileURLWithPath: "/opt/homebrew/Cellar/php@8.5/8.5.12/bin/php-config")

    private func package(_ body: String) throws -> PECLBuild.Manifest {
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://pear.php.net/dtd/package-2.0">
            <name>pecl_http</name><channel>pecl.php.net</channel>
            <version><release>4.3.1</release></version>
            \(body)
        </package>
        """
        return try PECLBuild.Manifest(xml: Data(text.utf8), package: "PECL_HTTP", version: "4.3.1")
    }

    func testSwooleBuildWithDefaultOptions() async throws {
        guard let path = ProcessInfo.processInfo.environment["DBBREW_TEST_SWOOLE"],
              let brew = Brew.detect(), let php = brew.installed("php@8.5.12") else {
            throw XCTSkip("Set DBBREW_TEST_SWOOLE to the official swoole-6.3.2.tgz archive")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let profile = PHPProfile(root: root, prefix: php)
        let ini = try await profile.load()
        let native = try PECLLibraries(package: "swoole", version: "6.3.2", options: [], brew: brew, phpPrefix: php)
        XCTAssertTrue(native.missing.isEmpty)
        let modules = try await PECLBuild.build(archive: URL(fileURLWithPath: path), package: "swoole",
            version: "6.3.2", prefix: php, brew: brew, directory: root, options: native.buildOptions([]),
            log: profile.log, dependencyPrefixes: native.prefixes)
        let file = try XCTUnwrap(modules.first?.file)
        let loaded = try await profile.validate(ini + "\nextension=\"\(file.path)\"\n")
        XCTAssertEqual(loaded.modules["swoole"], "6.3.2")
    }

    func testManifestSupportsDifferentModuleNameAndOptions() throws {
        let manifest = try package("""
            <providesextension>http</providesextension>
            <extsrcrelease>
                <configureoption name="enable-check" default="no"/>
                <configureoption name="with-lib" default="autodetect"/>
                <configureoption name="with-unset"/>
            </extsrcrelease>
            """)
        XCTAssertFalse(manifest.zend)
        XCTAssertEqual(manifest.module, "http")
        XCTAssertEqual(manifest.defaults, ["--enable-check=no", "--with-lib=autodetect"])
        let args = try PECLBuild.arguments(defaults: manifest.defaults,
                                           options: ["--disable-check", "--with-lib=/opt/homebrew/opt/mylib"],
                                           phpConfig: phpConfig)
        XCTAssertEqual(args, ["--with-php-config=" + phpConfig.path, "--disable-check", "--with-lib=/opt/homebrew/opt/mylib"])
    }

    func testZendAndLegacyFormatsAndIncorrectIdentities() throws {
        XCTAssertTrue(try package("<zendextsrcrelease/>").zend)
        let legacy = Data("<package><name>X</name><release><version>1.0</version></release></package>".utf8)
        XCTAssertNoThrow(try PECLBuild.Manifest(xml: legacy, package: "x", version: "1.0"))
        XCTAssertThrowsError(try PECLBuild.Manifest(xml: legacy, package: "x", version: "2.0"))
        XCTAssertThrowsError(try PECLBuild.Manifest(xml: legacy, package: "y", version: "1.0"))
    }

    func testConfigureOptionsCannotChangeTargetPHPOrContainShellInstructions() throws {
        for value in ["--with-php-config=/other/bin/php-config", "--without-php-config", "--prefix=/usr/local",
                      "--with-lib=$(pwd)", "--enable-fake; echo", "--enable-fake\n", "CC=cc", "-h"] {
            XCTAssertThrowsError(try PECLBuild.arguments(defaults: [], options: [value], phpConfig: phpConfig), value)
            XCTAssertThrowsError(try PECLBuild.arguments(defaults: [value], options: [], phpConfig: phpConfig), value)
        }
    }

    func testRejectUnsafeArchivesBeforeExtraction() throws {
        let row = "-rw-r--r--  0 1000   1000    35952 Dec  7  2025 "
        XCTAssertNoThrow(try PECLBuild.checkListing(row + "package.xml\n" + row + "apcu-5.1.28/config.m4"))
        for path in ["/tmp/evil", "../escape", "module/../../escape", "module/escape\\nname"] {
            XCTAssertThrowsError(try PECLBuild.checkListing(row + path))
        }
        for type in ["l", "h", "c", "b", "p"] {
            XCTAssertThrowsError(try PECLBuild.checkListing(type + row.dropFirst() + "link"))
        }
        XCTAssertThrowsError(try PECLBuild.checkListing(row + "dup\n" + row + "dup"))
        XCTAssertThrowsError(try PECLBuild.checkListing(row.replacingOccurrences(of: "35952", with: "1073741825") + "file"))
    }

    func testRepeatedTestPathCannotExemptAnUnverifiedArchive() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(count: 1474143).write(to: file)
        let row = "-rw-r--r--  0 1000 1000 1723 Dec 7 2026 " +
            "openswoole-26.11.1/tests/openswoole_http_server/max_request_execution_time.phpt\n"
        XCTAssertThrowsError(try PECLBuild.checkListing(row + row, archive: file))
    }

    func testImagickDuplicateHeaderRequiresVerifiedPackage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(count: 364008).write(to: file)
        let row = "-rw-r--r-- 0 1000 1000 6319 Dec 7 2026 imagick-3.8.1/php_imagemagick_version_defs.h\n"
        XCTAssertNoThrow(try PECLBuild.checkListing(row))
        XCTAssertThrowsError(try PECLBuild.checkListing(row + row, archive: file))
        XCTAssertThrowsError(try PECLBuild.checkListing(row + row))
    }

    func testMemcacheUsesPrivateZendForwardingHeadersOnlyWhenNeeded() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let php = root.appendingPathComponent("include/php")
        for name in ["Zend/zend_smart_string.h", "Zend/zend_smart_string_public.h", "ext/standard/php_smart_string.h"] {
            let file = php.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        var env = ["CPPFLAGS": "-Ikept"]
        try PECLBuild.prepareBuild(package: "memcache", version: "8.2", prefix: root, config: root,
                                   include: nil, loadedModules: [], arguments: [], dependencies: [], environment: &env)
        let folder = root.appendingPathComponent("dbbrew-compat/ext/standard")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["php_smart_string_public.h"])
        XCTAssertTrue(env["CPPFLAGS"]?.hasSuffix("-Ikept") == true)
        XCTAssertFalse(fm.fileExists(atPath: php.appendingPathComponent("ext/standard/php_smart_string_public.h").path))
    }

    func testHTTPRequiresBothLoadedRaphfAndStagedHeaders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("ext/raphf")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func prepare(_ modules: Set<String>) throws -> [String: String] {
            var env = [String: String]()
            try PECLBuild.prepareBuild(package: "pecl_http", version: "4.3.1", prefix: root, config: root,
                                       include: root, loadedModules: modules, arguments: [], dependencies: [], environment: &env)
            return env
        }
        XCTAssertTrue(try prepare(["raphf"]).isEmpty)
        try Data().write(to: dir.appendingPathComponent("php_raphf.h"))
        XCTAssertTrue(try prepare([]).isEmpty)
        let result = try prepare(["raphf"])
        XCTAssertEqual(result["PECL_cv_HAVE_EXT_raphf"], "yes")
        XCTAssertEqual(result["PECL_cv_EXT_raphf_INCDIR"], dir.path)
    }

    func testConfigureCompatibilityIsReleaseAndOptionSpecific() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("config.m4")
        let original = "for i in /usr/local /usr; do\nPHP_ADD_LIBRARY(stdc++,,XMLDIFF_SHARED_LIBADD)"
        try original.write(to: file, atomically: true, encoding: .utf8)
        var env = ["SDKROOT": "/SDK"]
        func prepare(_ name: String, _ version: String, _ args: [String] = []) throws {
            try PECLBuild.prepareBuild(package: name, version: version, prefix: root, config: root,
                                       include: nil, loadedModules: [], arguments: args, dependencies: [], environment: &env)
        }
        try prepare("oauth", "2.0.10", ["--without-curl"])
        try prepare("oauth", "2.0.9", ["--with-curl"])
        try prepare("xmldiff", "1.1.5")
        XCTAssertEqual(try String(contentsOf: file), original)
        try prepare("oauth", "2.0.10", ["--with-curl"])
        XCTAssertEqual(env["DBBREW_CURL_PREFIX"], "/SDK/usr")
        XCTAssertTrue(try String(contentsOf: file).contains("$DBBREW_CURL_PREFIX"))
        try prepare("xmldiff", "1.1.6")
        XCTAssertTrue(try String(contentsOf: file).contains("PHP_ADD_LIBRARY(c++,,XMLDIFF_SHARED_LIBADD)"))
    }

    func testNestedFileChecksumPrecedesBuild() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = try package("""
            <contents><dir name="/"><dir name="src">
                <file name="test.c" md5sum="900150983cd24fb0d6963f7d28e17f72"/>
            </dir></dir></contents>
            """)
        let file = folder.appendingPathComponent("src/test.c")
        try Data("abc".utf8).write(to: file)
        XCTAssertNoThrow(try manifest.verify(in: folder))
        try Data("changed".utf8).write(to: file)
        XCTAssertThrowsError(try manifest.verify(in: folder))
    }
}
