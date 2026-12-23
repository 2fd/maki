import AppKit
import SwiftUI

/// What only the window knows and can do: the cell editor that is open in it, and which keys belong to a text and not to the menu.
struct WindowReader: NSViewRepresentable {
    let context: WorkspaceContext

    func makeNSView(context: Context) -> WindowProbe { WindowProbe() }

    func updateNSView(_ view: WindowProbe, context: Context) {
        view.context = self.context
        self.context.window = { [weak view] in view?.window }
        self.context.closeCellEditor = { [weak view] in view?.window?.closeFieldEditor() ?? true }
        self.context.isCellEditorOpen = { [weak view] in (view?.window?.firstResponder as? NSText)?.grid != nil }
    }
}

/// It draws nothing.
final class WindowProbe: NSView {
    weak var context: WorkspaceContext?

    init() {
        super.init(frame: .zero)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(typingBegan), name: NSText.didBeginEditingNotification, object: nil)
        center.addObserver(self, selector: #selector(typingEnded), name: NSText.didEndEditingNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func typingBegan(_ notification: Notification) { if isCellEditor(notification.object) { context?.hasTextInCellEditor = true } }
    @objc private func typingEnded(_ notification: Notification) { if isCellEditor(notification.object) { context?.hasTextInCellEditor = false } }

    private func isCellEditor(_ object: Any?) -> Bool { (object as? NSText).map { $0.window === window && window != nil && $0.grid != nil } ?? false }

    /// ⌘⌫ clears the line in any text, and it is also the shortcut of “Delete rows”. The views of the window get the keys before the menu.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.isCommandDelete, let text = window?.firstResponder as? NSTextView, text.isEditable else { return super.performKeyEquivalent(with: event) }
        text.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine))
        return true
    }
}

private extension NSEvent {
    var isCommandDelete: Bool {
        type == .keyDown && modifierFlags.intersection([.command, .shift, .option, .control]) == .command && charactersIgnoringModifiers == "\u{7F}"
    }
}

private extension NSText {
    /// The grid whose cell it edits.
    var grid: NSTableView? { sequence(first: self as NSView, next: \.superview).lazy.compactMap { $0 as? NSTableView }.first }
}

extension NSWindow {
    /// Ends the edit of a field or a grid cell, and gives the focus back to its grid. Larger editors keep the focus.
    func closeFieldEditor() -> Bool {
        guard let text = firstResponder as? NSText else { return true }
        let grid = text.grid
        guard text.isFieldEditor || grid != nil else { return true }
        guard makeFirstResponder(nil) else { return false }
        if let grid { makeFirstResponder(grid) }
        return true
    }
}
