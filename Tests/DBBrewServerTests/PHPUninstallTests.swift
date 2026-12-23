import XCTest
import BrewCore
@testable import DBBrewServer

@MainActor
final class PHPUninstallTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default
    private var brew: Brew { Brew(executable: root.appendingPathComponent("bin/brew")) }
    private var app: URL { root.appendingPathComponent("Application Support") }
    private let rack = "dbbrew-php@8.5.12"
    private let version = "8.5.12"
    private var tap: URL { root.appendingPathComponent("Library/Taps/dbbrew/homebrew-local") }
    private var keg: URL { root.appendingPathComponent("Cellar/\(rack)/\(version)") }
    private var recipe: URL { tap.appendingPathComponent("Formula/\(rack).rb") }
    private var profile: PHPProfile { PHPProfile(root: app, prefix: keg) }
    private var runtime: URL { app.appendingPathComponent("Run/PHP/\(rack)/\(version)") }
    private var calls: URL { root.appendingPathComponent("calls") }
    private func write(_ at: URL, _ text: String = "fixture", executable: Bool = false) throws {
        try fm.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: at)
        if executable { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: at.path) }
    }

    private func fixture() throws -> Store {
        let script = #"""
        #!/bin/sh
        set -eu
        base="$(dirname "$(dirname "$0")")"
        echo "$*" >> "$base/calls"
        test "$HOMEBREW_NO_AUTOREMOVE" = 1
        test "$HOMEBREW_NO_AUTO_UPDATE" = 1
        test "$*" = "uninstall --formula dbbrew/local/dbbrew-php@8.5.12"
        if test -f "$base/fail"; then exit 1; fi
        if test -f "$base/stale"; then exit 0; fi
        mv "$base/Cellar/dbbrew-php@8.5.12/8.5.12" "$base/uninstalled"
        """#
        try write(brew.executable, script, executable: true)
        try write(tap.appendingPathComponent(".dbbrew-managed"), "DB Brew Server\n")
        try write(recipe)
        try write(keg.appendingPathComponent(".brew/\(rack).rb"))
        try write(keg.appendingPathComponent("INSTALL_RECEIPT.json"), #"{"source":{"tap":"dbbrew/local"}}"#)
        try write(keg.appendingPathComponent("sbin/php-fpm"), executable: true)
        try write(keg.deletingLastPathComponent().appendingPathComponent(".DS_Store"))
        try write(profile.ini)
        try write(profile.extensions.appendingPathComponent("nested/foo.so"))
        try write(runtime.appendingPathComponent("php-fpm.conf"))
        let brew = self.brew
        return Store(root: app, detectBrew: { brew })
    }

    private func waitForCompletion(_ store: Store) async throws {
        while store.busy != nil { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testRemovesJustTheApprovedVersionAndRefreshes() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let other = app.appendingPathComponent("PHP/dbbrew-php@8.6.1/8.6.1/php.ini")
        try write(other)
        try fm.createSymbolicLink(at: profile.extensions.appendingPathComponent("external"), withDestinationURL: other)
        let php = try XCTUnwrap(store.installedPHP.first)
        let plan = try XCTUnwrap(store.phpRemoval(for: php))
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        store.uninstallPHP(plan)
        try await waitForCompletion(store)
        XCTAssertNil(store.problem)
        XCTAssertEqual(try String(contentsOf: calls), "uninstall --formula dbbrew/local/dbbrew-php@8.5.12\n")
        for folder in [keg, runtime, profile.folder] {
            XCTAssertFalse(fm.fileExists(atPath: folder.deletingLastPathComponent().path), folder.path)
        }
        XCTAssertFalse(fm.fileExists(atPath: recipe.path))
        XCTAssertTrue(fm.fileExists(atPath: tap.appendingPathComponent(".dbbrew-managed").path))
        XCTAssertEqual(try String(contentsOf: other), "fixture")
        XCTAssertTrue(store.installedPHP.isEmpty)
    }

    func testStoppedDisabledAliasAndLegacyReferencesBlockRemoval() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let php = try XCTUnwrap(store.installedPHP.first)
        let stale = try XCTUnwrap(store.phpRemoval(for: php))
        var legacy = Instance(engine: .php, name: "PHP", port: 9000)
        legacy.formula = "php@8.5.12"
        var web = Instance(engine: .nginx, name: "Nginx", port: 8080)
        web.formula = "nginx"
        for ref in ["php@8.5.12", "php@8.5", "php", legacy.id.uuidString] {
            web.sites = [Site(host: "hello", root: root.path, php: ref, isEnabled: false)]
            try store.save(Workspace(instances: [legacy, web]))
            XCTAssertNil(store.phpRemoval(for: php), ref)
        }
        store.uninstallPHP(stale)
        try await waitForCompletion(store)
        XCTAssertNotNil(store.problem)
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        XCTAssertTrue(fm.fileExists(atPath: profile.ini.path))
    }

    func testDoesNotAdoptExistingHomebrewPHPOrUnverifiedTap() throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let external = root.appendingPathComponent("Cellar/php/8.6.1")
        try write(external.appendingPathComponent("sbin/php-fpm"), executable: true)
        try write(external.appendingPathComponent("INSTALL_RECEIPT.json"), #"{"source":{"tap":"homebrew/core"}}"#)
        try write(PHPProfile(root: app, prefix: external).ini)
        try fm.removeItem(at: tap.appendingPathComponent(".dbbrew-managed"))
        store.refresh()
        XCTAssertEqual(store.installedPHP.count, 2)
        for php in store.installedPHP { XCTAssertNil(store.phpRemoval(for: php)) }
    }

    func testRejectsChangedReceiptAndUnsafeDirectoriesBeforeBrew() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let php = try XCTUnwrap(store.installedPHP.first)
        let plan = try XCTUnwrap(store.phpRemoval(for: php))
        let receipt = keg.appendingPathComponent("INSTALL_RECEIPT.json")
        let original = try Data(contentsOf: receipt)
        try write(receipt, #"{"time":1,"source":{"tap":"dbbrew/local"}}"#)
        store.uninstallPHP(plan)
        try await waitForCompletion(store)
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        try original.write(to: receipt)
        let safe = root.appendingPathComponent("retained")
        try fm.moveItem(at: profile.folder.deletingLastPathComponent(), to: safe)
        try fm.createSymbolicLink(at: profile.folder.deletingLastPathComponent(), withDestinationURL: safe)
        store.uninstallPHP(plan)
        try await waitForCompletion(store)
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        XCTAssertTrue(fm.fileExists(atPath: profile.ini.path))
    }

    func testKeepsProfileAndRuntimeOnFailureOrUnchangedKeg() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        for mode in ["fail", "stale"] {
            let flag = root.appendingPathComponent(mode)
            try write(flag)
            let php = try XCTUnwrap(store.installedPHP.first)
            store.problem = nil
            store.uninstallPHP(try XCTUnwrap(store.phpRemoval(for: php)))
            try await waitForCompletion(store)
            XCTAssertNotNil(store.problem)
            for file in [profile.ini, runtime, recipe, keg] { XCTAssertTrue(fm.fileExists(atPath: file.path)) }
            try fm.removeItem(at: flag)
        }
        XCTAssertEqual(try String(contentsOf: calls).split(separator: "\n").count, 2)
    }

    func testRejectsDiskOnlySiteReferenceAddedAfterOpeningMenu() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let php = try XCTUnwrap(store.installedPHP.first)
        let plan = try XCTUnwrap(store.phpRemoval(for: php))
        var web = Instance(engine: .nginx, name: "Other", port: 8080)
        web.formula = "nginx"
        web.sites = [Site(host: "hello", root: root.path, php: "php@8.5", isEnabled: false)]
        try Workspace(instances: [web]).save(to: app)
        store.uninstallPHP(plan)
        try await waitForCompletion(store)
        XCTAssertNotNil(store.problem)
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        XCTAssertTrue(fm.fileExists(atPath: profile.ini.path))
    }

    func testRejectsChangedRecipeSharedRackAndRedirectedLink() throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let php = try XCTUnwrap(store.installedPHP.first)
        try write(recipe, "modified")
        store.refresh()
        XCTAssertNil(store.phpRemoval(for: php))
        try write(recipe)
        let sibling = keg.deletingLastPathComponent().appendingPathComponent("8.5.12_1")
        try write(sibling.appendingPathComponent("keep"))
        store.refresh()
        XCTAssertNil(store.phpRemoval(for: php))
        try fm.removeItem(at: sibling)
        let link = root.appendingPathComponent("opt/" + rack)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: profile.folder)
        store.refresh()
        XCTAssertNil(store.phpRemoval(for: php))
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: keg)
        store.refresh()
        XCTAssertNotNil(store.phpRemoval(for: php))
    }

    func testRunningServiceLockBlocksPreviouslyApprovedRemoval() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = try fixture()
        let php = try XCTUnwrap(store.installedPHP.first)
        let plan = try XCTUnwrap(store.phpRemoval(for: php))
        let fd = open(runtime.appendingPathComponent("service.log.guard").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        store.uninstallPHP(plan)
        try await waitForCompletion(store)
        XCTAssertNotNil(store.problem)
        XCTAssertNil(store.phpRemoval(for: php))
        XCTAssertFalse(fm.fileExists(atPath: calls.path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        store.refresh()
        XCTAssertNotNil(store.phpRemoval(for: php))
    }

    func testNewTapInstallGetsReceiptBoundProofThatSurvivesRelaunch() async throws {
        defer { try? fm.removeItem(at: root) }
        let script = #"""
        #!/bin/sh
        set -eu
        base="$(dirname "$(dirname "$0")")"
        test "$*" = "install --formula --skip-link vendor/tools/php@8.6"
        dest="$base/Cellar/php@8.6/8.6.1"
        mkdir -p "$dest/sbin"
        touch "$dest/sbin/php-fpm"
        chmod 700 "$dest/sbin/php-fpm"
        echo '{"source":{"tap":"vendor/tools"}}' > "$dest/INSTALL_RECEIPT.json"
        """#
        let brew = self.brew
        try write(brew.executable, script, executable: true)
        let store = Store(root: app, detectBrew: { brew })
        store.perform(.install("vendor/tools/php@8.6"))
        try await waitForCompletion(store)
        XCTAssertNil(store.problem)
        let reopened = Store(root: app, detectBrew: { brew })
        let php = try XCTUnwrap(reopened.installedPHP.first)
        XCTAssertNotNil(reopened.phpRemoval(for: php))
        try write(php.prefix.appendingPathComponent("INSTALL_RECEIPT.json"), #"{"time":1,"source":{"tap":"vendor/tools"}}"#)
        reopened.refresh()
        XCTAssertNil(reopened.phpRemoval(for: php))
    }
}
