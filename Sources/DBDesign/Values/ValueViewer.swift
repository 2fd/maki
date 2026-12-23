import DBCore
import DBLanguage
import SwiftUI

/// Shows one value whole (WIN-6): JSON as a tree or formatted, long text with line numbers, and bytes as a hex dump.
public struct ValueViewer: View {
    private let value: DBValue
    /// Small values are ready in the first frame, and changing the selected row does not flicker.
    private let immediate: ValueContent?
    @State private var loaded: (value: DBValue, content: ValueContent)?
    @State private var chosenFace: ValueContent.Face?

    public init(_ value: DBValue) {
        self.value = value
        immediate = value.isSmall ? ValueContent(value) : nil
    }

    public var body: some View {
        Group {
            if value.isNull {
                EmptyState("NULL", message: "This field has no value.", symbol: "circle.slash")
            } else if let content = immediate ?? (loaded?.value == value ? loaded?.content : nil) {
                viewer(content)
            } else {
                LoadingState("Preparing the value…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: value) {
            guard immediate == nil else { return }
            let content = await Self.prepare(value)
            if !Task.isCancelled { loaded = (value, content) }
        }
    }

    @concurrent
    private static func prepare(_ value: DBValue) async -> ValueContent { ValueContent(value) }

    private func viewer(_ content: ValueContent) -> some View {
        let face = chosenFace.flatMap { content.faces.contains($0) ? $0 : nil } ?? content.faces[0]
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                header(face, content, showsSize: true)
                header(face, content, showsSize: false)
            }
            Rectangle().fill(Palette.separator).frame(height: 1)
            if let notice = content.notice, face == .text || face == .formatted {
                Label(notice, systemImage: "scissors")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xSmall)
                    .background(Palette.warning.tint)
            }
            switch face {
            case .tree: if let outline = content.outline { JSONTreeView(outline: outline).id(value) }
            case .formatted: CodeTextPane(text: content.formatted, language: .mongo)
            case .text: CodeTextPane(text: content.text, language: nil)
            case .hex: HexDumpView(data: content.data)
            }
        }
        .background(Palette.surface)
    }

    private func header(_ face: ValueContent.Face, _ content: ValueContent, showsSize: Bool) -> some View {
        HStack(spacing: Spacing.small) {
            if content.faces.count > 1 {
                SegmentedNavigator("View as", selection: Binding { face } set: { chosenFace = $0 }, items: content.faces.map { ($0, $0.rawValue) })
                    .fixedSize()
            }
            if showsSize { Text(content.size).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1) }
            Spacer(minLength: 0)
            Button("Copy", systemImage: "document.on.document") { NSPasteboard.general.copy(copiedText(face, content)) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy")
        }
        .controlSize(.small)
        .padding(.horizontal, Spacing.small)
        .frame(height: Metrics.barHeight)
        .background(Palette.surfaceBar)
    }

    private func copiedText(_ face: ValueContent.Face, _ content: ValueContent) -> String {
        switch face {
        case .formatted: content.outline?.prettyPrinted() ?? ""
        case .tree, .text, .hex: value.displayText ?? ""
        }
    }
}

private extension DBValue {
    var isSmall: Bool {
        switch self {
        case .text(let text), .json(let text): text.utf8.count <= 32_000
        case .bytes(let data): data.count <= 32_000
        default: true
        }
    }
}

/// Read-only text with line numbers, find bar and optional colours.
struct CodeTextPane: NSViewRepresentable {
    let text: LaidOutText
    let language: QueryLanguage?

    @MainActor final class Coordinator { var text: LaidOutText? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> CodeView {
        let view = CodeView(font: Typography.data, tabWidth: 2)
        view.textView.isEditable = false
        view.textView.setAccessibilityLabel("Value")
        return view
    }

    func updateNSView(_ view: CodeView, context: Context) {
        guard context.coordinator.text != text else { return }
        context.coordinator.text = text
        view.show(text)
        // Longer texts stay without colours instead of stopping the window.
        let colored = text.text.utf8.count <= 300_000 ? language : nil
        view.setSpans(colored.map { SyntaxHighlighter.tokens(in: text.text, language: $0).map(ColoredSpan.init) } ?? [])
    }
}
