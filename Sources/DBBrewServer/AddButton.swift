import AppKit
import SwiftUI

/// On Ventura a SwiftUI button can draw its system focus ring as soon as the
/// window becomes key, before any click. Use AppKit for focus and key handling
/// while sharing the same SwiftUI face as the other controls.
struct AddButton: View {
    let title: String
    var primary = false
    var accessibilityTitle: String?
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let label = HStack(spacing: 6) {
            if primary { Image(systemName: "plus").font(.uiSmall.weight(.semibold)) }
            Text(title)
        }
        ControlButton.Face(label: label, primary: primary, iconOnly: false, pressed: false)
            .opacity(enabled ? 1 : 0.47)
            .accessibilityHidden(true)
            .overlay {
                AddControl(title: accessibilityTitle ?? title, primary: primary, action: action)
            }
    }
}

private struct AddControl: NSViewRepresentable {
    let title: String
    let primary: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Control {
        let button = Control(frame: .zero)
        button.title = ""
        button.isBordered = false
        button.focusRingType = .none
        button.target = button
        button.action = #selector(Control.trigger)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if primary {
            button.keyEquivalent = "n"
            button.keyEquivalentModifierMask = .command
        }
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.isEnabled = enabled
        button.setAccessibilityLabel(title)
        button.activate = action
    }

    final class Control: NSButton {
        var activate: (() -> Void)?
        private var keyboardFocus = false

        @objc func trigger() { activate?() }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            // Initial focus and sheet dismissal can also advance the key view.
            // Draw the inset only for an actual Tab / Shift-Tab keystroke.
            let event = NSApp.currentEvent
            keyboardFocus = event?.type == .keyDown && event?.keyCode == 48
                && window?.keyViewSelectionDirection != .directSelection
            needsDisplay = true
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            keyboardFocus = false
            needsDisplay = true
            return true
        }

        override func mouseDown(with event: NSEvent) {
            keyboardFocus = false
            needsDisplay = true
            super.mouseDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            if isHighlighted {
                NSColor.black.withAlphaComponent(0.14).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
            }
            if keyboardFocus {
                (keyEquivalent.isEmpty ? NSColor.labelColor : NSColor.white).setStroke()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 2, yRadius: 2).stroke()
            }
        }
    }
}
