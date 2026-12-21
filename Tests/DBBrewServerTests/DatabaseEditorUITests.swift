import BrewCore
import SwiftUI
import XCTest
@testable import DBBrewServer

final class DatabaseEditorUITests: XCTestCase {
    @MainActor
    private func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
    }

    @MainActor
    private func window<V: View>(_ host: NSHostingView<V>) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = host
        window.orderFront(nil)
        return window
    }

    @MainActor
    func testAccountWindowIncludesAllRowsOnFirstDisplay() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply(); try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root, detectBrew: { nil })
        for (engine, mode, rows) in [(Engine.mysql, DatabaseLogin.Mode.disabled, 3),
            (.postgresql, .account, 3), (.mariadb, .account, 3), (.redis, .disabled, 1),
            (.redis, .password, 3), (.redis, .account, 4), (.mongodb, .account, 5), (.memcached, .account, 4)] {
            let item = Instance(engine: engine, name: engine.title, port: 31419)
            let login = DatabaseLogin(mode: mode, username: mode == .account ? "developer" : "")
            let host = NSHostingView(rootView: DatabaseAccountEditor(store: store, item: item, login: login))
            let size = host.fittingSize
            XCTAssertEqual(size.width, 490)
            XCTAssertGreaterThanOrEqual(size.height, CGFloat(150 + 44 * rows), engine.title)
        }
    }

    @MainActor
    func testResetButtonGeneratesOnlyUntilSavedAndLeavesRedisStopped() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply(); try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root)
        guard let prefix = store.brew?.installed("redis") else { throw XCTSkip("Needs Redis") }
        let item = Instance(engine: .redis, name: "Cache", port: 31419, directory: root.appendingPathComponent("data").path)
        try store.save(Workspace(instances: [item]))
        let profile = store.databaseProfile(item)
        let login = DatabaseLogin(mode: .password, username: "")
        try await store.saveDatabaseLogin(login, replacing: .initial(.redis), password: UUID().uuidString, for: item)
        let marker = URL(fileURLWithPath: item.directory).appendingPathComponent(".db-brew-database.json")
        let original = try Data(contentsOf: marker)
        let host = NSHostingView(rootView: DatabaseAccountEditor(store: store, item: item, login: login))
        let panel = window(host)
        defer { panel.orderOut(nil) }
        try await Task.sleep(nanoseconds: 150_000_000)
        try click(panel, x: 58, y: 30)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(try Data(contentsOf: marker), original)
        try click(panel, x: 441, y: 30)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if store.busy == nil, try Data(contentsOf: marker) != original { break }
        }
        XCTAssertNotEqual(try Data(contentsOf: marker), original)
        XCTAssertEqual(try profile.login(), login)
        XCTAssertNoThrow(try profile.prepare(prefix: prefix))
        XCTAssertTrue(store.runner.active.isEmpty)
    }

    @MainActor
    func testEditorSavesOnlyTheSelectedConfigurationWhileStopped() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply(); try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root, detectBrew: { nil })
        let item = Instance(engine: .mysql, name: "SQL", port: 31419, directory: root.appendingPathComponent("data").path)
        try store.save(Workspace(instances: [item]))
        let file = try XCTUnwrap(store.databaseProfile(item).config)
        let host = NSHostingView(rootView: DatabaseConfigurationEditor(store: store, item: item, file: file))
        let panel = window(host)
        defer { panel.orderOut(nil) }
        func editor(_ view: NSView) -> NSTextView? {
            if let result = view as? NSTextView { return result }
            return view.subviews.lazy.compactMap { editor($0) }.first
        }
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if editor(host) != nil { break }
        }
        let text = try XCTUnwrap(editor(host))
        XCTAssertEqual(text.string, file.defaults)
        let changed = "[mysqld]\nmax_connections=53\n"
        text.string = changed
        text.didChangeText()
        try await Task.sleep(nanoseconds: 100_000_000)
        try click(panel, x: 620, y: 31)
        for _ in 0..<100 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if store.busy == nil, try file.load() == changed { break }
        }
        XCTAssertEqual(try file.load(), changed)
        XCTAssertTrue(store.runner.active.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.directory))
    }
}
