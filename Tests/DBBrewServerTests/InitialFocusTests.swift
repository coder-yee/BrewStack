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
        try await checkFocus(ContentView(store: store).frame(width: 930, height: 590)) { window in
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
        try await checkFocus(SettingsView(store: store))
    }

    @MainActor
    private func checkFocus<V: View>(_ view: V, afterTab: (NSWindow) async throws -> Void = { _ in }) async throws {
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
        if NSApp.isFullKeyboardAccessEnabled {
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
