import XCTest
import BrewCore
@testable import DBBrewServer

final class PHPManagerTests: XCTestCase {
    func testInstallSuccessRequiresAnExplicitSelectionBeforeReinstall() {
        var state = PECLInstallSelection()
        let latest = PECLRelease(package: "memcached", version: "3.4.0", stability: "stable")
        let previous = PECLRelease(package: "memcached", version: "3.3.0", stability: "stable")
        XCTAssertFalse(state.canInstall)
        state.select(latest)
        XCTAssertTrue(state.canInstall)
        state.didInstall()
        XCTAssertFalse(state.canInstall)
        state.refresh()
        XCTAssertFalse(state.canInstall)
        let revision = state.revision
        state.select(latest)
        XCTAssertGreaterThan(state.revision, revision)
        XCTAssertTrue(state.canInstall)
        state.didInstall()
        state.select(previous)
        XCTAssertTrue(state.canInstall)
        state.didInstall()
        state.select(nil)
        XCTAssertFalse(state.canInstall)
        state.select(PECLRelease(package: "memcache", version: "8.2", stability: "stable"))
        XCTAssertTrue(state.canInstall)
    }

    func testAliasesPreferPatchAndKeepThirdPartyIdentity() {
        let old = URL(fileURLWithPath: "/test/Cellar/php@8.5/8.5.9_2")
        let new = URL(fileURLWithPath: "/test/Cellar/php/8.5.12")
        let paths = ["php": new, "php@8.5.12": new, "tools/custom/php@8.5": old,
                     "tools/custom/php@8.5.9": old, "mysql": URL(fileURLWithPath: "/test/Cellar/mysql/9.9.9")]
        XCTAssertEqual(PHPVersion.pin("tools/custom/php@8.5", at: old), "tools/custom/php@8.5.9")
        XCTAssertEqual(PHPVersion.installed(in: paths).map(\.formula), ["php@8.5.12", "tools/custom/php@8.5.9"])
        XCTAssertEqual(PHPVersion.installed(in: paths).map(\.version), ["8.5.12", "8.5.9"])
    }

    func testNewerExactReleasePrecedesAnOlderDefault() {
        var catalog = VersionCatalog()
        catalog.available = [VersionEntry(formula: "php", version: "8.6.0"),
                             VersionEntry(formula: "php@8.5", version: "8.5.13")]
        catalog.extra = [VersionEntry(formula: "php@8.6.1", version: "8.6.1"),
                         VersionEntry(formula: "php@8.5.9", version: "8.5.9")]
        let choices = PHPVersion.installEntries(catalog, paths: [:], query: "")
        XCTAssertEqual(choices.map(\.version), ["8.6.1", "8.6.0", "8.5.13", "8.5.9"])
    }

    func testOldUnversionedKegDoesNotHideNewerPatch() {
        var catalog = VersionCatalog()
        catalog.available = [VersionEntry(formula: "php", version: "8.6.1")]
        let old = URL(fileURLWithPath: "/test/Cellar/php/8.6.0")
        let paths = ["php": old, "php@8.6.0": old]
        let options = PHPVersion.installEntries(catalog, paths: paths, query: "")
        XCTAssertEqual(options.map(\.version), ["8.6.0", "8.6.1"])
        XCTAssertEqual(options.last?.formula, "php@8.6.1")
        XCTAssertEqual(PHPVersion.installEntries(catalog, paths: paths, query: "8.6.1").count, 1)
    }

    @MainActor
    func testReusingAReleaseDoesNotCreateAServiceOrRunPHP() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let brew = Brew(executable: root.appendingPathComponent("bin/brew"))
        let keg = root.appendingPathComponent("Cellar/php/8.5.12")
        let program = keg.appendingPathComponent("sbin/php-fpm")
        try fm.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: program)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        try Data(#"{"source":{"tap":"homebrew/core"}}"#.utf8).write(to: keg.appendingPathComponent("INSTALL_RECEIPT.json"))
        let store = Store(root: root, detectBrew: { brew })
        XCTAssertEqual(store.installedPHP.map(\.formula), ["php@8.5.12"])
        store.perform(.install("php@8.5.12"))
        while store.busy != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(store.problem)
        XCTAssertEqual(store.installedSelection(for: "php@8.5")?.formula, "php@8.5.12")
        XCTAssertTrue(store.runner.active.isEmpty)
        XCTAssertTrue(store.workspace.instances.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("workspace.json").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Run").path))
    }
}
