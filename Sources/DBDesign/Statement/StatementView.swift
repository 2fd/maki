import AppKit
import SwiftUI

/// Shows a statement exactly as it will run, for approval (APR-3): with syntax colours, line numbers and hidden characters
/// spelled out. Long lines wrap, and a text that does not fit says how much is left. It takes the height it needs, up to the
/// one offered.
public struct StatementView: View {
    private let statement: StatementText
    @State private var viewport = StatementViewport()

    public init(_ statement: StatementText) { self.statement = statement }

    public var body: some View {
        VStack(spacing: 0) {
            if statement.revealed.count > 0 { notice }
            StatementTextView(statement: statement, viewport: viewport)
            if viewport.overflows { StatementFooter(size: statement.sizeDescription, viewport: viewport) }
        }
        .background(Palette.surface)
        .clipShape(.rect(cornerRadius: Metrics.cornerRadius))
        .overlay { RoundedRectangle(cornerRadius: Metrics.cornerRadius).strokeBorder(Palette.separator) }
    }

    private var notice: some View {
        let count = statement.revealed.count
        let title = count == 1 ? "1 hidden character is shown as a code" : "\(count.formatted()) hidden characters are shown as codes"
        return HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: "eye.trianglebadge.exclamationmark")
            Text("\(Text(title).fontWeight(.semibold)): \(statement.replacedNames.joined(separator: ", "))")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundStyle(Palette.warning)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .background(Palette.warning.tint)
        .accessibilityElement(children: .combine)
    }
}

private struct StatementTextView: NSViewRepresentable {
    let statement: StatementText
    let viewport: StatementViewport

    func makeCoordinator() -> Coordinator { Coordinator(viewport) }

    func makeNSView(context: Context) -> CodeView {
        let view = CodeView(font: Typography.data)
        view.textView.isEditable = false
        view.textView.setAccessibilityLabel("Statement")
        view.onViewportChange = { [weak view, coordinator = context.coordinator] in
            if let view { coordinator.viewportChanged(in: view) }
        }
        return view
    }

    func updateNSView(_ view: CodeView, context: Context) {
        guard context.coordinator.statement != statement else { return }
        context.coordinator.statement = statement
        view.show(statement)
        context.coordinator.viewportChanged(in: view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let offered = proposal.height ?? .infinity
        guard statement.isMeasurable || !offered.isFinite else { return CGSize(width: width, height: offered) }
        let needed = statement.isMeasurable ? nsView.contentHeight(forWidth: width) : 400
        return CGSize(width: width, height: min(needed, offered))
    }

    @MainActor
    final class Coordinator {
        var statement: StatementText?
        private let viewport: StatementViewport

        init(_ viewport: StatementViewport) { self.viewport = viewport }

        func viewportChanged(in view: CodeView) {
            // Later, because SwiftUI may be updating views right now, and measuring may have to finish a layout.
            Task { [weak self, weak view] in
                guard let self, let view, let statement, view.textView.visibleRect.height > 0 else { return }
                let rest = view.rest(isMeasurable: statement.isMeasurable)
                viewport.update(overflows: view.textView.frame.height > view.textView.visibleRect.height + 1, rest: rest)
            }
        }
    }
}

private extension CodeView {
    /// What is below the visible part. A row cut by the edge counts. The empty space under the last row does not.
    func rest(isMeasurable: Bool) -> StatementViewport.Rest {
        guard isMeasurable, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
            return textView.visibleRect.maxY >= textView.frame.height - 1 ? .nothing : .unknown
        }
        layoutManager.ensureLayout(for: container)
        let end = layoutManager.usedRect(for: container).maxY + textView.textContainerOrigin.y
        let hidden = end - textView.visibleRect.maxY - 1
        return hidden > 0 ? .rows(Int((hidden / textView.rowHeight).rounded(.up))) : .nothing
    }

    func show(_ statement: StatementText) {
        let text = NSMutableAttributedString(string: statement.layout.text, attributes: textView.typingAttributes)
        if !statement.rightToLeftRuns.isEmpty {
            // Quotes and commas between two Hebrew or Arabic texts would swap places on screen. Forcing one direction, with those
            // texts nested in it, keeps the pieces in the order in which they run.
            let forced = NSWritingDirection.leftToRight.rawValue | NSWritingDirectionFormatType.override.rawValue
            let nested = NSWritingDirection.rightToLeft.rawValue | NSWritingDirectionFormatType.embedding.rawValue
            text.addAttribute(.writingDirection, value: [forced], range: NSRange(location: 0, length: text.length))
            for run in statement.rightToLeftRuns { text.addAttribute(.writingDirection, value: [forced, nested], range: NSRange(run)) }
        }
        show(statement.layout, attributed: text)
        textView.decorations = statement.codes.map { .init(range: NSRange($0), style: .code) }
        setSpans(statement.spans)
    }
}
