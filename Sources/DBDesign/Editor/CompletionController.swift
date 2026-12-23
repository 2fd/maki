import AppKit
import Observation
import SwiftUI

/// Asks for completions while the user types, shows them and inserts the chosen one.
@MainActor
final class CompletionController {
    var provider: EditorCompletionProvider?

    private weak var textView: CodeTextView?
    private let model = CompletionListModel()
    private var wordStart = 0
    private var task: Task<Void, Never>?
    private var panel: NSPanel?
    private var isInserting = false

    init(textView: CodeTextView) {
        self.textView = textView
        model.onChoose = { [weak self] in self?.accept() }
    }

    private var isOpen: Bool { !model.items.isEmpty }

    // MARK: Events of the text view

    func userTyped(_ text: String) {
        guard !isInserting else { return }
        guard let last = text.unicodeScalars.last, last == "." || last == "$" || Self.isWordPart(last) else { return close() }
        request(isExplicit: false)
    }

    func requestExplicitly() { request(isExplicit: true) }

    /// Also after each letter and each deletion.
    func selectionChanged() {
        guard isOpen, !isInserting else { return }
        filter()
    }

    /// Returns true when the list used the key.
    func handle(_ selector: Selector) -> Bool {
        guard isOpen else { return false }
        switch selector {
        case #selector(NSResponder.moveDown): model.move(by: 1)
        case #selector(NSResponder.moveUp): model.move(by: -1)
        case #selector(NSResponder.insertNewline), #selector(NSResponder.insertTab):
            // The word is already complete, so the key does what it does without the list.
            guard word != model.items[model.selection].insertion else { close(); return false }
            accept()
        case #selector(NSResponder.cancelOperation): close()
        default: return false
        }
        return true
    }

    func close() {
        task?.cancel()
        task = nil
        model.show([], query: "")
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    // MARK: Requests

    private func request(isExplicit: Bool) {
        task?.cancel()
        guard let provider, let textView, textView.selectedRange().length == 0, !textView.hasMarkedText() else { return }
        let text = textView.string, cursor = textView.selectedRange().location
        task = Task { [weak self] in
            // One request per pause, not per letter.
            if !isExplicit { try? await Task.sleep(for: .milliseconds(40)) }
            guard !Task.isCancelled else { return }
            let list = await provider(EditorCompletionRequest(text: text, cursor: cursor, isExplicit: isExplicit))
            guard !Task.isCancelled else { return }
            self?.show(list, cursor: cursor, isExplicit: isExplicit)
        }
    }

    private func show(_ list: EditorCompletionList?, cursor: Int, isExplicit: Bool) {
        guard let list, let textView, textView.selectedRange() == NSRange(location: cursor, length: 0),
              list.range.lowerBound >= 0, list.range.upperBound == cursor, !list.items.isEmpty else { return close() }
        wordStart = list.range.lowerBound
        let query = word ?? ""
        // Nothing to offer once the word is one of the suggestions.
        guard isExplicit || !list.items.contains(where: { $0.insertion == query }) else { return close() }
        model.show(list.items, query: query)
        openPanel()
    }

    /// The word being completed; `nil` when the cursor left it.
    private var word: String? {
        guard let textView else { return nil }
        let text = textView.source, selection = textView.selectedRange()
        guard selection.length == 0, selection.location >= wordStart, selection.location <= text.length else { return nil }
        let word = text.substring(with: NSRange(location: wordStart, length: selection.location - wordStart))
        return word.unicodeScalars.dropFirst().allSatisfy(Self.isWordPart) ? word : nil
    }

    /// Narrows the open list at once, while the provider works on the new text.
    private func filter() {
        guard isOpen else { return }
        guard let word, !(word.isEmpty && wordStart > 0) else { return close() }
        let items = FuzzyMatcher.rank(model.items, query: word.trimmingCharacters(in: ["\"", "`"])) { $0.label }.map(\.item)
        guard !items.isEmpty else { return close() }
        model.show(items, query: word)
        openPanel()
    }

    private func accept() {
        guard let textView, isOpen, word != nil else { return close() }
        let insertion = model.items[model.selection].insertion
        let range = NSRange(wordStart..<textView.selectedRange().location)
        isInserting = true
        textView.insertText(insertion, replacementRange: range)
        isInserting = false
        close()
    }

    private static func isWordPart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "$" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    // MARK: Panel

    private func openPanel() {
        // An editor that is not on screen has nowhere to show the list; the keys still work.
        guard let textView, let window = textView.window, window.isVisible else { return }
        let panel = panel ?? makePanel()
        self.panel = panel
        let size = CompletionList.size(for: model.items.count)
        let word = textView.firstRect(forCharacterRange: NSRange(location: wordStart, length: 0), actualRange: nil)
        let screen = window.screen?.visibleFrame ?? .infinite
        var origin = NSPoint(x: min(word.minX - CompletionList.labelInset, screen.maxX - size.width), y: word.minY - size.height - Spacing.xSmall)
        if origin.y < screen.minY { origin.y = word.maxY + Spacing.xSmall }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: CompletionList(model: model))
        return panel
    }
}

@MainActor @Observable
final class CompletionListModel {
    private(set) var items: [EditorCompletion] = []
    private(set) var selection = 0
    private(set) var query = ""
    @ObservationIgnored var onChoose: () -> Void = {}

    func show(_ items: [EditorCompletion], query: String) {
        self.items = items
        self.query = query
        selection = 0
    }

    func move(by offset: Int) {
        guard !items.isEmpty else { return }
        selection = (selection + offset + items.count) % items.count
    }

    func choose(_ index: Int) {
        selection = index
        onChoose()
    }
}

struct CompletionList: View {
    let model: CompletionListModel

    /// Distance from the edge to the labels, so that they line up with the word in the editor.
    static let labelInset: CGFloat = 32
    private static let rowHeight: CGFloat = 22, maximumRows = 10

    static func size(for count: Int) -> CGSize {
        CGSize(width: 340, height: CGFloat(min(max(count, 1), maximumRows)) * rowHeight + 2 * Spacing.xSmall)
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.items.enumerated()), id: \.offset) { index, item in
                        row(item, isSelected: index == model.selection)
                            .onTapGesture { model.choose(index) }
                    }
                }
                .padding(Spacing.xSmall)
            }
            .onChange(of: model.selection) { _, selection in reader.scrollTo(selection) }
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.separator) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }

    private func row(_ item: EditorCompletion, isSelected: Bool) -> some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: item.kind.symbol)
                .font(.system(size: 11))
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(Palette.textSecondary))
                .frame(width: 16)
                .accessibilityLabel(item.kind.name)
            Text(FuzzyMatcher.match(model.query, in: item.label)?.highlighted(item.label) ?? AttributedString(item.label))
                .font(Typography.dataFont)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: Spacing.small)
            if let detail = item.detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(Palette.textSecondary))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(Palette.text))
        .padding(.horizontal, Spacing.xSmall)
        .frame(height: Self.rowHeight)
        .background(isSelected ? AnyShapeStyle(Color(nsColor: .selectedContentBackgroundColor)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 5))
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private extension EditorCompletion.Kind {
    var symbol: String {
        switch self {
        case .keyword: "textformat"
        case .function: "function"
        case .table: "tablecells"
        case .view: "eye"
        case .column: "rectangle.split.3x1"
        case .schema: "folder"
        case .database: "cylinder"
        case .other: "chevron.right"
        }
    }

    var name: String {
        switch self {
        case .keyword: "Keyword"
        case .function: "Function"
        case .table: "Table"
        case .view: "View"
        case .column: "Column"
        case .schema: "Schema"
        case .database: "Database"
        case .other: "Suggestion"
        }
    }
}
