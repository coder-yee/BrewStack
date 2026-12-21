import BrewCore
import SwiftUI
import XCTest
@testable import DBBrewServer

final class PHPIniEditorTests: XCTestCase {
    @MainActor
    private func editor(in view: NSView) -> NSTextView? {
        if let result = view as? NSTextView { return result }
        return view.subviews.lazy.compactMap { self.editor(in: $0) }.first
    }

    @MainActor
    func testEditorLoadsAndSavesTargetWithoutStartingIdlePHP() async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DBBrew-editor-\(UUID())")
        let language: AppLanguage = tr("zh", "en") == "zh" ? .chinese : .english
        defer { language.apply(); try? fm.removeItem(at: root) }
        let store = Store(root: root)
        guard let php = store.installedPHP.first else { throw XCTSkip("No PHP") }
        let profile = store.profile(for: php)
        let original = try await profile.load()
        let host = NSHostingView(rootView: PHPIniEditor(store: store, php: php))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 670, height: 470),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.alphaValue = 0
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if editor(in: host) != nil { break }
        }
        let text = try XCTUnwrap(editor(in: host))
        XCTAssertEqual(text.string, original)
        XCTAssertFalse(text.isAutomaticQuoteSubstitutionEnabled)
        let changed = original + "\n[PHP]\nmemory_limit=182M\n"
        text.string = changed
        text.didChangeText()
        try await Task.sleep(nanoseconds: 80_000_000)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 620, y: 31),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 25_000_000)
            if store.busy == nil, try String(contentsOf: profile.ini) == changed { break }
        }
        XCTAssertEqual(try String(contentsOf: profile.ini), changed)
        XCTAssertTrue(store.runner.active.isEmpty)
    }
}
