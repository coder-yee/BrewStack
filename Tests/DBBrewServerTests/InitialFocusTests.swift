import BrewCore
import SwiftUI
import XCTest
@testable import DBBrewServer

final class InitialFocusTests: XCTestCase {
    @MainActor
    func testWorkspaceOpensWithoutFocusingDatabase() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root, detectBrew: { nil })
        store.page = .http
        store.busy = "Checking"
        try await checkFocus(ContentView(store: store).frame(width: 930, height: 590),
                             choices: SectionID.allCases.map(\.title), selected: [SectionID.http.title]) { window in
            XCTAssertEqual(store.page, .http)
            try await press(" ", code: 49, in: window)
            XCTAssertEqual(store.page, .database, "The first Tab should reach the first sidebar item")
        }
    }

    @MainActor
    func testSettingsOpensWithoutFocusingAppearance() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(root: root, detectBrew: { nil })
        let system = tr("跟随系统", "System")
        try await checkFocus(SettingsView(store: store),
                             choices: [system, tr("浅色", "Light"), tr("深色", "Dark"), system, "中文", "English"],
                             selected: [system, system])
    }

    @MainActor
    private func buttons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { buttons(in: $0) }
    }

    @MainActor
    private func checkFocus<V: View>(_ view: V, choices: [String], selected: [String],
                                     afterTab: (NSWindow) async throws -> Void = { _ in }) async throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds: 30_000_000)
        let initial = try XCTUnwrap(window.firstResponder as? NSView)
        XCTAssertEqual(initial.focusRingType, .none)
        XCTAssertFalse(initial.canBecomeKeyView)
        let controls = buttons(in: host).filter { choices.contains($0.accessibilityLabel() ?? "") }
        XCTAssertEqual(controls.compactMap { $0.accessibilityLabel() }.sorted(), choices.sorted())
        XCTAssertEqual(controls.filter { $0.isAccessibilitySelected() }.compactMap { $0.accessibilityLabel() }.sorted(),
                       selected.sorted())
        for button in controls {
            XCTAssertEqual(button.focusRingType, .none)
            XCTAssertEqual(button.cell?.focusRingType, NSFocusRingType.none)
            XCTAssertTrue(button.keyEquivalent.isEmpty)
        }
        if NSApp.isFullKeyboardAccessEnabled {
            // A window or sheet can advance the key view after initial focus
            // has already been set. This is not a Tab keystroke.
            window.selectNextKeyView(nil)
            let automatic = try XCTUnwrap(window.firstResponder as? NSView)
            XCTAssertTrue(automatic.canBecomeKeyView)
            XCTAssertTrue(controls.contains { $0 === automatic })
            XCTAssertEqual(automatic.focusRingType, .none, "Automatic focus must not draw a system ring")
            XCTAssertTrue(window.makeFirstResponder(initial))

            try await press("\t", code: 48, in: window)
            XCTAssertTrue((window.firstResponder as? NSView)?.canBecomeKeyView == true)
            try await afterTab(window)
        }
        window.close()
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(window.firstResponder === initial)
        if NSApp.isFullKeyboardAccessEnabled {
            window.selectPreviousKeyView(nil)
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertTrue((window.firstResponder as? NSView)?.canBecomeKeyView == true)
        }
    }

    @MainActor
    private func press(_ key: String, code: UInt16, in window: NSWindow) async throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
    }
}
