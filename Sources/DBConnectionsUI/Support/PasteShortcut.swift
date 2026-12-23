import AppKit
import SwiftUI

/// Receives ⌘V before the main menu, wherever the focus is. Put it in the background of a window or a sheet.
struct PasteShortcut: NSViewRepresentable {
    /// Gets whether a text field has the focus. False leaves the event to it.
    let action: @MainActor (_ isEditingText: Bool) -> Bool

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) { view.action = action }

    final class Receiver: NSView {
        var action: (@MainActor (Bool) -> Bool)?

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
            // While a sheet is open, the event is for the sheet.
            guard event.type == .keyDown, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v",
                  let window, window.attachedSheet == nil, let action else { return super.performKeyEquivalent(with: event) }
            return action(window.firstResponder is NSText)
        }
    }
}
