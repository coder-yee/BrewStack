import XCTest
import SwiftUI
@testable import DBBrewServer

final class AddButtonTests: XCTestCase {
    @MainActor
    private func controls(_ view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(controls)
    }

    @MainActor
    func testClickAndCommandNDeliverOneActionEachWithoutARing() async throws {
        _ = NSApplication.shared
        var count = 0
        let content = NSHostingView(rootView: AddButton(title: "添加服务", primary: true) {
            count += 1
        }.frame(width: 130, height: 50))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 130, height: 50),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(controls(content).first)
        XCTAssertTrue(window.makeFirstResponder(button))
        button.performClick(nil)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(button.focusRingType, .none)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "n",
            charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        XCTAssertTrue(button.performKeyEquivalent(with: event))
        XCTAssertEqual(count, 2)
        XCTAssertEqual(button.focusRingType, .none)
    }

    @MainActor
    func testAddCommandHasNoSystemFocusRingOnFirstLayoutAndSectionChange() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = Store(root: root)
        let content = NSHostingView(rootView: ContentView(store: store).frame(width: 930, height: 590))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 930, height: 590),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = content
        for page in [SectionID.database, .http, .php, .http] {
            store.page = page
            try await Task.sleep(nanoseconds: 40_000_000)
            content.layoutSubtreeIfNeeded()
            let commands = controls(content).filter { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command }
            XCTAssertEqual(commands.count, 1, page.rawValue)
            let button = try XCTUnwrap(commands.first)
            XCTAssertEqual(button.focusRingType, .none)
            XCTAssertGreaterThanOrEqual(button.bounds.width, 70)
            XCTAssertEqual(button.bounds.height, 30, accuracy: 0.5)
            XCTAssertTrue(button.isEnabled)
            XCTAssertNotNil(button.action)
            XCTAssertEqual(button.accessibilityLabel(), page.action)
            // AppKit reassigns the first responder after a sheet has closed.
            XCTAssertTrue(window.makeFirstResponder(button))
            XCTAssertEqual(button.focusRingType, .none)
            XCTAssertTrue(window.makeFirstResponder(nil))
        }
    }
}
