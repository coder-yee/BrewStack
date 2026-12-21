import Foundation
import XCTest
@testable import BrewCore

final class PECLDependencyGraphTests: XCTestCase {
    private let target = PECLRelease(package: "demo", version: "1.0", stability: "stable")

    private func dependency(_ name: String, _ bounds: String = "") -> String {
        "<package><name>\(name)</name><channel>pecl.php.net</channel>\(bounds)</package>"
    }

    private func resolve(_ manifests: [String: String], target root: PECLRelease? = nil, options: [String] = [],
                         modules: [String: String] = [:], managed: [PECLConfiguration.Entry] = []) async throws -> PECLDependencyGraph {
        let catalog = PECLCatalog { path, _ in
            let parts = path.split(separator: "/").map(String.init)
            if path == "rest/p/packages.xml" {
                return Data("<a><c>pecl.php.net</c><p>APCu</p><p>apcu_bc</p><p>redis</p></a>".utf8)
            }
            guard parts.count == 4, parts[1] == "r" else { throw Problem("No category fixture") }
            let package = parts[2], file = parts[3]
            if file == "allreleases.xml" {
                let releases = manifests.keys.filter { $0.hasPrefix(package + "-") }.sorted().map {
                    let version = $0.dropFirst(package.count + 1)
                    let state = version.contains("RC") ? "beta" : "stable"
                    return "<r><v>\(version)</v><s>\(state)</s></r>"
                }.joined()
                return Data("<a><p>\(package)</p><c>pecl.php.net</c>\(releases)</a>".utf8)
            }
            let version = String(file.dropFirst("package.".count).dropLast(4))
            guard let deps = manifests[package + "-" + version] else { throw Problem("Missing \(path)") }
            return Data("""
                <package><name>\(package)</name><version><release>\(version)</release></version>
                <channel>pecl.php.net</channel><dependencies><required><php><min>5.0</min></php>
                \(deps)</required></dependencies></package>
                """.utf8)
        }
        let inventory = PHPProfile.Inventory(version: "8.5.12", modules: modules, zend: [], file: "/php.ini")
        return try await PECLDependencyGraph.resolve(root ?? target, options: options, catalog: catalog,
                                                     inventory: inventory, managed: managed)
    }

    func testReusesMatchingModulesAndLeavesExplicitUpgradeLast() async throws {
        let plan = try await resolve([
            "demo-1.0": dependency("APCu", "<min>5.1.0</min>") + "<extension><name>opcache</name></extension>"
        ], modules: ["apcu": "5.1.28", "Zend OPcache": "8.5.12", "Demo": "0.9"])
        XCTAssertEqual(plan.steps.map(\.release), [target])
        XCTAssertEqual(Set(plan.reused), ["apcu", "Zend OPcache"])
        XCTAssertTrue(plan.enable.isEmpty)
    }

    func testDependenciesAreStableFirstUniqueAndOrdered() async throws {
        let plan = try await resolve([
            "demo-1.0": dependency("child") + dependency("sibling"),
            "child-3.0RC1": "", "child-2.0": dependency("shared"), "child-1.0": "",
            "sibling-1.0": dependency("SHARED", "<max>1.9</max>"),
            "shared-2.0": "", "shared-1.5": "", "shared-1.1": ""
        ])
        XCTAssertEqual(plan.steps.map(\.release.id), ["shared-1.5", "child-2.0", "sibling-1.0", "demo-1.0"])
    }

    func testValidDisabledModuleIsEnabledAfterItsOwnDependencies() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".so")
        try Data([1]).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = PECLConfiguration(";extension=\"\(file.path)\" ; DB Brew PECL apcu_bc 1.0.5\n")
        let manifests = ["demo-1.0": "<extension><name>apc</name></extension>",
                         "apcu_bc-1.0.5": dependency("apcu"), "apcu-5.1.24": ""]
        let plan = try await resolve(manifests, managed: saved.entries)
        XCTAssertEqual(plan.steps.map(\.release.id), ["apcu-5.1.24", "apcu_bc-1.0.5", "demo-1.0"])
        XCTAssertEqual(plan.enable, ["apcu_bc"])
        try FileManager.default.removeItem(at: file)
        let missing = try await resolve(manifests, managed: saved.entries)
        XCTAssertTrue(missing.enable.isEmpty)
        XCTAssertEqual(missing.steps.map(\.release.id), plan.steps.map(\.release.id))
    }

    func testFeatureFlagsPromoteOnlySelectedSerializers() async throws {
        let redis = PECLRelease(package: "redis", version: "6.3.0", stability: "stable")
        let plan = try await resolve(["redis-6.3.0": "", "igbinary-3.2.0": ""], target: redis,
                                     options: ["--enable-redis-igbinary", "--enable-redis-msgpack=no"],
                                     modules: ["session": "8.5.12", "json": "8.5.12", "hash": "8.5.12"])
        XCTAssertEqual(Set(plan.reused), ["session", "json", "hash"])
        XCTAssertEqual(plan.steps.map(\.release.id), ["igbinary-3.2.0", "redis-6.3.0"])
        let memcached = PECLRelease(package: "memcached", version: "3.3.0", stability: "stable")
        let other = try await resolve(["memcached-3.3.0": "", "msgpack-1.0": "", "msgpack-2.0RC1": "", "msgpack-2.1RC1": ""],
                                      target: memcached, options: ["--enable-memcached-msgpack=yes", "--disable-memcached-session"])
        XCTAssertEqual(other.steps.map(\.release.id), ["msgpack-2.1RC1", "memcached-3.3.0"])
    }

    func testRedisDefaultsCanBeOverriddenAndMsgpackHasVersionFloor() async throws {
        let redis = PECLRelease(package: "redis", version: "6.3.0", stability: "stable")
        let plan = try await resolve(["redis-6.3.0": "", "msgpack-2.0.2": "", "msgpack-2.0.3RC1": "", "msgpack-2.0.3": ""],
                                     target: redis, options: ["--disable-redis-session", "--enable-redis-json=no",
                                                              "--enable-redis-msgpack"], modules: ["hash": "8.5.12"])
        XCTAssertEqual(plan.reused, ["hash"])
        XCTAssertEqual(plan.steps.map(\.release.id), ["msgpack-2.0.3", "redis-6.3.0"])
        XCTAssertEqual(plan.steps.last?.requirements.first { $0.name == "msgpack" }?.minimum, "2.0.3")
    }

    func testMemcacheEventAndCoroutineOptionsUseSelectedPHPExtensions() async throws {
        for (name, version, option, module) in [("memcache", "8.2", "memcache-session", "session"),
                                               ("event", "4.0.2", "event-sockets", "sockets")] {
            let selected = PECLRelease(package: name, version: version, stability: "stable")
            let normal = try await resolve([selected.id: ""], target: selected, modules: [module: "8.5.12"])
            XCTAssertEqual(normal.reused, [module])
            let disabled = try await resolve([selected.id: ""], target: selected,
                                             options: ["--enable-" + option, "--disable-" + option])
            XCTAssertTrue(disabled.reused.isEmpty)
        }
        let selected = PECLRelease(package: "openswoole", version: "26.11.1", stability: "stable")
        let sockets = try await resolve([selected.id: ""], target: selected,
                                        options: ["--enable-sockets", "--enable-mysqlnd", "--enable-hook-curl=no"],
                                        modules: ["sockets": "8.5.12", "mysqlnd": "8.5.12"])
        XCTAssertEqual(sockets.reused, ["sockets", "mysqlnd"])
    }

    func testRejectsCyclesAndIncompatibleOrUnavailableDependencies() async throws {
        let sample = "<extension><name>igbinary</name><conflicts/></extension>"
        for manifests in [
            ["demo-1.0": dependency("other"), "other-1.0": dependency("demo")],
            ["demo-1.0": dependency("child"), "child-1.0": sample],
            ["demo-1.0": dependency("igbinary", "<min>4.0</min>")],
            ["demo-1.0": dependency("child", "<exclude>1.0</exclude>"), "child-1.0": ""],
            ["demo-1.0": "<extension><name>mbstring</name></extension>"],
            ["demo-1.0": "<extension><name>doesnotexist</name></extension>"]
        ] {
            do {
                _ = try await resolve(manifests, modules: ["IGBinary": "3.1.1"])
                XCTFail("Resolved invalid dependencies \(manifests)")
            } catch {
                XCTAssertFalse(error.localizedDescription.hasPrefix("Missing "), error.localizedDescription)
            }
        }
    }
}
