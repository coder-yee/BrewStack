import Foundation
import XCTest
@testable import BrewCore

final class PHPProfileTests: XCTestCase {
    func testOwnedDirectivesPreserveUnrelatedSettingsAndUpgradeOnlyOneVersion() throws {
        let base = "; apcu disabled manually\r\nextension=\"manual.so\"\r\n[HOST=site.test]\r\npost_max_size=128M\r\n"
        let a = URL(fileURLWithPath: "/User Folder/1/apcu.so")
        let b = URL(fileURLWithPath: "/User Folder/2/apcu.so")
        let x = URL(fileURLWithPath: "/User Folder/x/xdebug.so")
        let first = try PECLConfiguration(base).installing(package: "APCu", version: "5.1.27", modules: [(a, false)])
        let both = try PECLConfiguration(first).installing(package: "xdebug", version: "3.5.3", modules: [(x, true)])
        XCTAssertTrue(both.contains("zend_extension=\"\(x.path)\""))
        let off = try PECLConfiguration(both).setting("apcu", enabled: false)
        XCTAssertEqual(PECLConfiguration(off).entries.map(\.enabled), [false, true])
        XCTAssertEqual(try PECLConfiguration(off).setting("APCu", enabled: true), both)
        let upgraded = try PECLConfiguration(off).installing(package: "apcu", version: "5.1.28", modules: [(b, false)])
        XCTAssertFalse(upgraded.contains(a.path))
        XCTAssertTrue(upgraded.contains("extension=\"manual.so\"\r\nextension=\"\(b.path)\""))
        XCTAssertTrue(upgraded.hasSuffix("[HOST=site.test]\r\npost_max_size=128M\r\n"))
        XCTAssertEqual(PECLConfiguration(upgraded).entries.flatMap(\.files), [b, x])
        XCTAssertThrowsError(try PECLConfiguration(base).setting("manual", enabled: false))
    }

    func testRecompilingWithANewDependencyLoadsItFirst() throws {
        let a = URL(fileURLWithPath: "/profile/redis.so")
        let b = URL(fileURLWithPath: "/profile/igbinary.so")
        let first = try PECLConfiguration("; notes\n").installing(package: "redis", version: "6.3.0", modules: [(a, false)])
        let both = try PECLConfiguration(first).installing(package: "igbinary", version: "3.2.17", modules: [(b, false)])
        let ordered = PECLConfiguration(both).ordering([PECLRequirement(name: "igbinary")], before: "redis")
        XCTAssertTrue(ordered.hasPrefix("; notes\nextension=\"/profile/igbinary.so\""))
        XCTAssertEqual(PECLConfiguration(ordered).entries.count, 2)
    }

    func testNewlineInADirectiveIsRejected() {
        let file = URL(fileURLWithPath: "/tmp/bad\nextension=fake.so")
        XCTAssertThrowsError(try PECLConfiguration("").installing(package: "ok", version: "1", modules: [(file, false)]))
        XCTAssertThrowsError(try PECLConfiguration("").installing(package: "abc\n", version: "1", modules: [(file, false)]))
    }

    func testRealConfigChecksAndConflictProtection() async throws {
        guard let brew = Brew.detect(), let prefix = brew.installed("php@8.5.12") ?? brew.installed("php") else {
            throw XCTSkip("A local PHP installation is needed")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("测试 配置 \(UUID())")
        defer { try? fm.removeItem(at: root) }
        let profile = PHPProfile(root: root, prefix: prefix)
        let initial = try await profile.load()
        let report = try await profile.inventory()
        XCTAssertTrue(report.modules.keys.contains("Core"))
        let change = initial + "\nmemory_limit = 150M\n"
        _ = try await profile.validate(change)
        try profile.replace(change, expecting: initial)
        XCTAssertThrowsError(try profile.replace(initial, expecting: initial))
        for bad in ["extension=\"/definitely-missing/file.so\"", "[oops\nbroken ="] {
            do {
                _ = try await profile.validate(change + "\n" + bad)
                XCTFail("Accepted invalid php.ini")
            } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        }
        let actual = try await profile.load()
        XCTAssertEqual(actual, change)
    }
}
