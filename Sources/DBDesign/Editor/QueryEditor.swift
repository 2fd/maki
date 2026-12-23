import AppKit
import DBLanguage
import SwiftUI

/// The query editor (QRY-1, QRY-2): syntax colours, line numbers, matching brackets, indentation, completion, and find and
/// replace with ⌘F and ⌥⌘F.
///
/// Give each tab its own identity with `.id(…)`: the undo history belongs to the view.
public struct QueryEditor: View {
    @Binding private var text: String
    @Binding private var selection: Range<Int>
    private let language: QueryLanguage
    private let style: EditorStyle
    private let marker: EditorMarker?
    private let completions: EditorCompletionProvider?
    private let isFocusedOnAppear: Bool
    private let onCommand: @MainActor (EditorCommand) -> Void

    /// - Parameters:
    ///   - selection: UTF-16 offsets in `text`; empty for a cursor.
    ///   - marker: position of the last error.
    ///   - onCommand: called for ⌘↩, ⌘⇧↩ and ⌘. while the editor has the focus.
    public init(text: Binding<String>, selection: Binding<Range<Int>>, language: QueryLanguage, style: EditorStyle = EditorStyle(),
                marker: EditorMarker? = nil, completions: EditorCompletionProvider? = nil, isFocusedOnAppear: Bool = false,
                onCommand: @escaping @MainActor (EditorCommand) -> Void = { _ in }) {
        _text = text
        _selection = selection
        self.language = language
        self.style = style
        self.marker = marker
        self.completions = completions
        self.isFocusedOnAppear = isFocusedOnAppear
        self.onCommand = onCommand
    }

    public var body: some View {
        EditorRepresentable(input: .init(text: $text, selection: $selection, language: language, style: style, marker: marker,
                                         completions: completions, isFocusedOnAppear: isFocusedOnAppear, onCommand: onCommand))
    }
}

struct EditorInput {
    @Binding var text: String
    @Binding var selection: Range<Int>
    let language: QueryLanguage
    let style: EditorStyle
    let marker: EditorMarker?
    let completions: EditorCompletionProvider?
    let isFocusedOnAppear: Bool
    let onCommand: @MainActor (EditorCommand) -> Void
}

private struct EditorRepresentable: NSViewRepresentable {
    let input: EditorInput

    func makeCoordinator() -> EditorController { EditorController(input: input) }
    func makeNSView(context: Context) -> CodeView { context.coordinator.codeView }
    func updateNSView(_ view: CodeView, context: Context) { context.coordinator.update(input) }
    static func dismantleNSView(_ view: CodeView, coordinator: EditorController) { coordinator.stop() }
}
