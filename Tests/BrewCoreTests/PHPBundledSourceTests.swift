import XCTest
@testable import BrewCore

final class PHPBundledSourceTests: XCTestCase {
    func testOnlyOfferAbsentModulesAndRespectDisabledEntries() throws {
        let ini = try PECLConfiguration("").installing(package: "shmop", version: "8.5.12",
            modules: [(URL(fileURLWithPath: "/test/shmop.so"), false)])
        let entries = PECLConfiguration(try PECLConfiguration(ini).setting("shmop", enabled: false)).entries
        let names = PHPBundledSource.missing(version: "8.5.12", loaded: ["SysVMsg": "", "ftp": ""], managed: entries)
        XCTAssertEqual(names, ["sysvsem", "sysvshm", "calendar", "soap", "bz2"])
        XCTAssertTrue(PHPBundledSource.missing(version: "8.5.12RC1", loaded: [:], managed: []).isEmpty)
    }

    func testCorruptCachedAndDownloadedSourcesFailBeforeExtraction() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cache) }
        try Data("invalid".utf8).write(to: cache.appendingPathComponent("test--php-8.5.12.tar.xz"))
        var requested = [String]()
        for version in ["8.5.12", "7.4.33", "8.5.12/../bad"] {
            do {
                _ = try await PHPBundledSource.load(version: version, network: BrewNetwork(), cache: cache) { archive in
                    requested.append(archive.urlString)
                    return Data("wrong version".utf8)
                }
                XCTFail("Accepted invalid PHP source")
            } catch is Problem {}
        }
        XCTAssertEqual(requested, ["https://www.php.net/distributions/php-8.5.12.tar.xz",
                                   "https://www.php.net/distributions/php-7.4.33.tar.gz"])
    }

    func testBuildAndLoadBundledExtensionsWithSelectedPHP() async throws {
        guard let path = ProcessInfo.processInfo.environment["DBBREW_TEST_PHP_SOURCE"], let brew = Brew.detect() else {
            throw XCTSkip("Set DBBREW_TEST_PHP_SOURCE to a matching PHP 8.5.12 tar.xz")
        }
        let version = ProcessInfo.processInfo.environment["DBBREW_TEST_PHP_VERSION"] ?? "8.5.12"
        let prefix = try XCTUnwrap(brew.installed("php@" + version))
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let profile = PHPProfile(root: root, prefix: prefix)
        var text = try await profile.load()
        let inventory = try await profile.inventory()
        XCTAssertEqual(inventory.version, version)
        let cache = URL(fileURLWithPath: path).deletingLastPathComponent()
        let source = try await PHPBundledSource.load(version: version, network: brew.network, cache: cache) { _ in
            try Data(contentsOf: URL(fileURLWithPath: path))
        }
        let missing = PHPBundledSource.missing(version: version, loaded: inventory.modules, managed: [])
        for name in missing {
            let modules = try await source.build(name, prefix: prefix, brew: brew, directory: root, log: profile.log)
            text = try PECLConfiguration(text).installing(package: name, version: version, modules: modules.map { ($0.file, $0.isZend) })
            let report = try await profile.validate(text)
            XCTAssertNotNil(report.modules[name])
            print("PASS PHP", version, name)
        }
        let final = try await profile.validate(text)
        XCTAssertTrue(PHPBundledSource.missing(version: version, loaded: final.modules, managed: []).isEmpty)
    }
}
