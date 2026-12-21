import SwiftUI
import XCTest
import BrewCore
@testable import DBBrewServer

final class SettingsIntegrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        AppLanguage.system.apply()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    func testSavingLanguageUpdatesExistingWindowAndNewPrompts() async throws {
        _ = NSApplication.shared
        let store = Store(root: root, detectBrew: { nil })
        store.page = .http
        let content = NSHostingView(rootView: ContentView(store: store).frame(width: 930, height: 590))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 930, height: 590),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = content
        func addButton(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.keyEquivalent == "n" { return button }
            for child in view.subviews {
                if let button = addButton(child) { return button }
            }
            return nil
        }
        for language in [AppLanguage.chinese, .english, .chinese] {
            var edited = store.preferences
            edited.language = language
            try store.savePreferences(edited)
            try await Task.sleep(nanoseconds: 50_000_000)
            content.layoutSubtreeIfNeeded()
            let button = try XCTUnwrap(addButton(content))
            XCTAssertEqual(button.accessibilityLabel(), language == .english ? "Add Service" : "添加服务")
            XCTAssertEqual(Request.install("php").action, language == .english ? "Install" : "安装")
            XCTAssertEqual(store.page, .http)
        }
    }

    @MainActor
    func testRestoredSettingsReachInstallAndInvalidChangeKeepsPreviousNetwork() async throws {
        let executable = root.appendingPathComponent("prefix/bin/brew")
        let fm = FileManager.default
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        set -eu
        [ "$HOMEBREW_BOTTLE_DOMAIN" = "https://mirrors.ustc.edu.cn/homebrew-bottles" ]
        [ "$HOMEBREW_API_DOMAIN" = "$HOMEBREW_BOTTLE_DOMAIN/api" ]
        [ "$https_proxy" = "http://127.0.0.1:8118" ]
        case "$*" in
          'install --formula --only-dependencies --dry-run php') exit 0 ;;
          'info --json=v2 --formula php')
            echo '{"formulae":[{"name":"php","full_name":"php","tap":"homebrew/core","versions":{"stable":"8.6.0"}}]}'
            exit 0 ;;
          'install --formula --skip-link php') ;;
          *) exit 90 ;;
        esac
        directory="${0%/*}/../opt/php/sbin"
        /bin/mkdir -p "$directory"
        : > "$directory/php-fpm"
        /bin/chmod 700 "$directory/php-fpm"
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let detect = { Brew(executable: executable) }
        let store = Store(root: root, detectBrew: detect)
        store.catalogs[.php] = VersionCatalog()
        var draft = store.preferences
        draft.mirrorID = "ustc"
        draft.proxy = BrewProxy(enabled: true, port: "8118")
        try store.savePreferences(draft)
        XCTAssertTrue(store.catalogs.isEmpty)
        let reopened = Store(root: root, detectBrew: detect)
        XCTAssertEqual(reopened.preferences, draft)
        let network = try draft.network()
        draft.proxy.port = "0"
        XCTAssertThrowsError(try reopened.savePreferences(draft))
        reopened.refresh()
        XCTAssertEqual(reopened.brew?.network, network)
        XCTAssertEqual(reopened.preferences, store.preferences)
        XCTAssertFalse(fm.fileExists(atPath: reopened.installLog.path))
        reopened.perform(.install("php"))
        for _ in 0..<100 where reopened.busy != nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNil(reopened.problem)
        XCTAssertNil(reopened.busy)
        XCTAssertNotNil(reopened.paths["php"])
        try reopened.savePreferences(AppPreferences())
        XCTAssertEqual(reopened.brew?.network, BrewNetwork())
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("workspace.json").path))
    }
}
