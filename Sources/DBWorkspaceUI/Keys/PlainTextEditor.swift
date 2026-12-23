import AppKit
import DBDesign
import SwiftUI

/// A text without a language: the value of a key. macOS must not "improve" it with curly quotes or other corrections.
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    /// What the text is, for VoiceOver.
    let label: String
    var isEditable = true
    var isFocusedOnAppear = false

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        // With a layout manager of its own the view is one of TextKit 1, which tells its delegate about an undo too.
        let storage = NSTextStorage(), layoutManager = NSLayoutManager(), container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        let view = NSTextView(frame: .zero, textContainer: container)
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.autoresizingMask = .width
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = Palette.surface.nsColor
        scrollView.documentView = view
        view.isRichText = false
        view.isEditable = isEditable
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.font = Typography.data
        view.textColor = Palette.text.nsColor
        view.backgroundColor = Palette.surface.nsColor
        view.insertionPointColor = Palette.text.nsColor
        view.textContainerInset = NSSize(width: Spacing.xSmall, height: Spacing.small)
        view.setAccessibilityLabel(label)
        view.string = text
        view.delegate = context.coordinator
        if isFocusedOnAppear { Task { [weak view] in if let view { view.window?.makeFirstResponder(view) } } }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scrollView.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        /// Its own: the edits are of no use once the editor is gone.
        private let undoManager = UndoManager()

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { text.wrappedValue = view.string }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }
    }
}

/// The start of some bytes as offset, digits and characters.
enum HexText {
    static let maximumBytes = 64 * 1_024
    private static let bytesPerRow = 16

    static func dump(_ data: Data) -> String {
        let bytes = Array(data.prefix(maximumBytes))
        return stride(from: 0, to: bytes.count, by: bytesPerRow).map { start in
            let row = bytes[start..<min(start + bytesPerRow, bytes.count)]
            let digits = row.enumerated().map { ($0 == 8 ? " " : "") + padded($1, 2) }.joined(separator: " ")
            let characters = String(String.UnicodeScalarView(row.map { (0x20..<0x7F).contains($0) ? Unicode.Scalar($0) : "·" }))
            return "\(padded(start, 8))  \(digits.padding(toLength: bytesPerRow * 3, withPad: " ", startingAt: 0))  \(characters)"
        }
        .joined(separator: "\n")
    }

    private static func padded(_ number: some BinaryInteger, _ width: Int) -> String {
        let digits = String(number, radix: 16)
        return String(repeating: "0", count: max(width - digits.count, 0)) + digits
    }
}
