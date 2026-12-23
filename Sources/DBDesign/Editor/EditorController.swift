import AppKit
import DBLanguage

/// Keeps the text view and the bindings of `QueryEditor` in step.
@MainActor
final class EditorController: NSObject, NSTextViewDelegate {
    let codeView: CodeView
    private var textView: CodeTextView { codeView.textView }
    private let completion: CompletionController
    private let undo = UndoManager()

    private var input: EditorInput
    /// The text of the view as a Swift string, to compare it with the binding without copying it.
    private var text = ""
    private var tokens: [HighlightToken] = []
    private var marker: EditorMarker?
    private var highlighting: Task<Void, Never>?
    /// True while the binding, and not the user, changes the view.
    private var isUpdating = false

    init(input: EditorInput) {
        self.input = input
        codeView = CodeView(font: input.style.font, tabWidth: input.style.tabWidth)
        completion = CompletionController(textView: codeView.textView)
        super.init()
        textView.delegate = self
        textView.allowsUndo = true
        textView.highlightsCurrentLine = true
        textView.isFocusedOnAppear = input.isFocusedOnAppear
        textView.setAccessibilityLabel("Query")
        textView.onType = { [completion] in completion.userTyped($0) }
        textView.onComplete = { [completion] in completion.requestExplicitly() }
        textView.onKeyEquivalent = { [weak self] in self?.handleShortcut($0) ?? false }
        completion.provider = input.completions
        isUpdating = true
        defer { isUpdating = false }
        textView.wrapsLines = input.style.wrapsLines
        replaceText(with: input.text)
        undo.removeAllActions()
        select(input.selection)
        show(input.marker)
    }

    func stop() {
        highlighting?.cancel()
        completion.close()
    }

    func update(_ new: EditorInput) {
        let old = input
        input = new
        completion.provider = new.completions
        isUpdating = true
        defer { isUpdating = false }
        if new.style != old.style {
            textView.setFont(new.style.font, tabWidth: new.style.tabWidth)
            textView.wrapsLines = new.style.wrapsLines
            codeView.needsLayout = true
        }
        if new.text != text { replaceText(with: new.text) } else if new.language != old.language { highlight() }
        if new.selection != selection { select(new.selection) }
        if new.marker != old.marker { show(new.marker) }
    }

    // MARK: Text and selection

    private var selection: Range<Int> { Range(textView.selectedRange()) ?? 0..<0 }

    private func select(_ range: Range<Int>) {
        let range = NSRange(range.clamped(to: 0..<textView.source.length))
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        cursorMoved()
    }

    private func replaceText(with text: String) {
        completion.close()
        apply(TextEdit(range: NSRange(location: 0, length: textView.source.length), replacement: text, selection: NSRange(location: 0, length: 0)))
    }

    /// Changes the text as if the user had typed it, so that undo works.
    private func apply(_ edit: TextEdit) {
        guard textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textView.textStorage?.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: textView.typingAttributes))
        textView.didChangeText()
        textView.setSelectedRange(edit.selection)
        textView.scrollRangeToVisible(edit.selection)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        text = textView.string
        text.makeContiguousUTF8()
        codeView.textDidChange()
        show(nil)
        highlight()
        cursorMoved()
        if !isUpdating, input.text != text { input.text = text }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating else { return }
        cursorMoved()
        completion.selectionChanged()
        if input.selection != selection { input.selection = selection }
    }

    func textDidEndEditing(_ notification: Notification) { completion.close() }

    private func cursorMoved() {
        codeView.gutter.currentLine = selection.isEmpty ? codeView.lines.line(at: selection.lowerBound) : nil
        updateDecorations()
    }

    // MARK: Colours and marks

    /// Text that takes less than a frame to colour at once. Longer ones are coloured in the background, and enormous ones not at all.
    private static let immediateLength = 60_000, maximumLength = 5_000_000

    private func highlight() {
        highlighting?.cancel()
        let text = text, language = input.language
        let length = textView.source.length
        if length <= Self.immediateLength { return show(SyntaxHighlighter.tokens(in: text, language: language)) }
        tokens = []
        guard length <= Self.maximumLength else { return codeView.setSpans([]) }
        highlighting = Task { [weak self] in
            let tokens = await Self.tokens(in: text, language: language)
            guard !Task.isCancelled, let self else { return }
            show(tokens)
            updateDecorations()
        }
    }

    @concurrent
    private static func tokens(in text: String, language: QueryLanguage) async -> [HighlightToken] {
        SyntaxHighlighter.tokens(in: text, language: language)
    }

    private func show(_ tokens: [HighlightToken]) {
        self.tokens = tokens
        codeView.setSpans(tokens.map(ColoredSpan.init))
    }

    private func show(_ marker: EditorMarker?) {
        self.marker = marker
        guard let marker else {
            codeView.gutter.errorLine = nil
            return updateDecorations()
        }
        let range = markedRange(marker)
        codeView.gutter.errorLine = (codeView.lines.line(at: range.location), marker.message)
        updateDecorations()
        textView.scrollRangeToVisible(range)
    }

    /// The word at the position of the error. An error at the end of the text marks the last character.
    private func markedRange(_ marker: EditorMarker) -> NSRange {
        let length = textView.source.length
        let offset = min(max(marker.offset, 0), max(length - 1, 0))
        let index = tokens.partitioningIndex { $0.range.upperBound > offset }
        if index < tokens.count, tokens[index].range.contains(offset) { return NSRange(tokens[index].range) }
        return NSRange(location: offset, length: min(1, length - offset))
    }

    private func updateDecorations() {
        var decorations: [CodeTextView.Decoration] = []
        if selection.isEmpty, let (first, second) = BracketMatcher.pair(at: selection.lowerBound, in: textView.source, tokens: tokens) {
            decorations = [first, second].sorted().map { .init(range: NSRange(location: $0, length: 1), style: .bracket) }
        }
        if let marker {
            let range = markedRange(marker)
            decorations.removeAll { NSIntersectionRange($0.range, range).length > 0 }
            decorations.append(.init(range: range, style: .error))
            decorations.sort { $0.range.location < $1.range.location }
        }
        textView.decorations = decorations
    }

    // MARK: Keys

    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        if completion.handle(selector) { return true }
        let text = textView.source, selection = view.selectedRange(), indentation = input.style.indentation
        switch selector {
        case #selector(NSResponder.insertNewline): apply(indentation.newline(in: text, selection: selection))
        case #selector(NSResponder.insertTab): apply(indentation.tab(in: text, selection: selection))
        case #selector(NSResponder.insertBacktab): apply(indentation.backtab(in: text, selection: selection))
        default: return false
        }
        return true
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        switch (event.charactersIgnoringModifiers ?? "", event.shortcutModifiers) {
        case ("\r", .command), ("\u{3}", .command):
            completion.close()
            if let fragment = EditorFragment.current(in: text, selection: selection, language: input.language) { input.onCommand(.run(fragment)) }
        case ("\r", [.command, .shift]), ("\u{3}", [.command, .shift]):
            completion.close()
            input.onCommand(.runAll)
        case (".", .command):
            input.onCommand(.cancel)
        default: return false
        }
        return true
    }
}
