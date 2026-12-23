import AppKit
import SwiftUI

/// The search field of the system. Esc clears it; the arrow keys can move the selection of a list while the user types.
public struct SearchField: View {
    public enum Move: Sendable, Hashable { case up, down }

    @Binding private var text: String
    private let prompt: String
    private let isFocusedOnAppear: Bool
    private let onMove: ((Move) -> Void)?
    private let onSubmit: (() -> Void)?

    public init(text: Binding<String>, prompt: String, isFocusedOnAppear: Bool = false, onMove: ((Move) -> Void)? = nil, onSubmit: (() -> Void)? = nil) {
        _text = text
        self.prompt = prompt
        self.isFocusedOnAppear = isFocusedOnAppear
        self.onMove = onMove
        self.onSubmit = onSubmit
    }

    public var body: some View {
        Representable(text: $text, prompt: prompt, isFocusedOnAppear: isFocusedOnAppear, onMove: onMove, onSubmit: onSubmit)
    }
}

private struct Representable: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let isFocusedOnAppear: Bool
    let onMove: ((SearchField.Move) -> Void)?
    let onSubmit: (() -> Void)?

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusingSearchField()
        field.isFocusedOnAppear = isFocusedOnAppear
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: Representable

        init(parent: Representable) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp) where parent.onMove != nil: parent.onMove?(.up)
            case #selector(NSResponder.moveDown) where parent.onMove != nil: parent.onMove?(.down)
            case #selector(NSResponder.insertNewline) where parent.onSubmit != nil: parent.onSubmit?()
            default: return false
            }
            return true
        }
    }
}

private final class FocusingSearchField: NSSearchField {
    var isFocusedOnAppear = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard isFocusedOnAppear, window != nil else { return }
        isFocusedOnAppear = false
        focusSoon()
    }
}
