import SwiftUI
import XCTest
import BrewCore
@testable import DBBrewServer

final class PHPSourcePickerTests: XCTestCase {
    @MainActor
    func testConfirmedSourceResolvesToTheInstalledSiteVersion() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let keg = root.appendingPathComponent("Cellar/dbbrew-php@7.4.33/7.4.33")
        let fpm = keg.appendingPathComponent("sbin/php-fpm")
        try fm.createDirectory(at: fpm.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: fpm)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fpm.path)
        try Data(#"{"source":{"tap":"dbbrew/local"}}"#.utf8).write(to: keg.appendingPathComponent("INSTALL_RECEIPT.json"))
        let store = Store(root: root, detectBrew: { Brew(executable: root.appendingPathComponent("bin/brew")) })
        let link = "https://www.php.net/distributions/php-7.4.33.tar.gz"
        let confirmation = Request.install(link)
        XCTAssertTrue(confirmation.title.contains("PHP 7.4.33"))
        XCTAssertTrue(confirmation.detail.contains("OpenSSL 3"))
        XCTAssertFalse(confirmation.title.contains("https://"))
        store.perform(confirmation)
        for _ in 0..<100 where store.busy != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(store.busy)
        XCTAssertNil(store.problem)
        let selected = try XCTUnwrap(store.installedSelection(for: link))
        XCTAssertEqual(selected.formula, "php@7.4.33")
        XCTAssertEqual(selected.prefix.path, keg.path)
        XCTAssertFalse(store.paths.keys.contains(link))
        XCTAssertTrue(store.runner.active.isEmpty)
    }

    @MainActor
    func testOnlyOffersNewOfficialArchivesInThePHPInstaller() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = Store(root: root, detectBrew: { nil })
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = "https://www.php.net/distributions/php-7.4.33.tar.gz"
        let recent = "https://www.php.net/distributions/php-8.3.15.tar.gz"
        var choices = [String]()
        @MainActor func clickInstall(_ query: String, engine: Engine = .php, installOnly: Bool = true) async throws {
            let before = choices.count
            let menu = VersionMenu(store: store, engine: engine, selected: "", snapshot: VersionCatalog(),
                                   installOnly: installOnly, query: query) { choices.append($0) }
            let content = NSHostingView(rootView: menu)
            let size = content.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.alphaValue = 0
            window.contentView = content
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(choices.count, before, "Pasting a URL must not start installation")
            let target = NSPoint(x: size.width - 44, y: size.height - 80)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: target,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        try await clickInstall("  " + legacy + " ")
        try await clickInstall(recent)
        XCTAssertEqual(choices, [legacy, recent])

        try await clickInstall("https://www.php.net.example.org/distributions/php-7.4.33.tar.gz")
        try await clickInstall(legacy, installOnly: false)
        try await clickInstall(legacy, engine: .mysql, installOnly: false)
        store.paths["tools/custom/php@7.4"] = root.appendingPathComponent("Cellar/php@7.4/7.4.33_2")
        store.paths["php@8.3.15"] = root.appendingPathComponent("Cellar/php@8.3.15/8.3.15")
        try await clickInstall(legacy)
        try await clickInstall(recent)
        XCTAssertEqual(choices, [legacy, recent])
        XCTAssertNil(store.busy)
    }
}
