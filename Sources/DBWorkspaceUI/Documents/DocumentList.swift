import DBDesign
import SwiftUI

/// Documents as JSON, one under the other (DOC-1). It shares the selection with the grid.
struct DocumentList: View {
    @Environment(WorkspaceModel.self) private var workspace

    /// Extended JSON.
    let documents: [String]
    var status: [Int: GridRowStatus] = [:]
    var firstNumber = 1
    @Binding var selection: GridSelection
    /// What the context menu offers, besides copying.
    var commands: [WorkspaceCommand] = []

    @State private var previews: [DocumentPreview] = []
    /// The ones that the user wants to see whole.
    @State private var expanded: [Int: DocumentPreview] = [:]

    var body: some View {
        List(selection: rows) {
            ForEach(previews) { preview in
                DocumentRow(preview: expanded[preview.id] ?? preview, number: firstNumber + preview.id, status: status[preview.id], expand: expand)
                    .tag(preview.id)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparatorTint(Palette.separator.color)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.surface)
        .contextMenu(forSelectionType: Int.self) { _ in RowMenuItems(commands: commands) } primaryAction: { _ in workspace.perform(.edit) }
        .onDeleteCommand { workspace.perform(.deleteRows) }
        .copyable(copiedText.map { [$0] } ?? [])
        .overlay { if previews.isEmpty, !documents.isEmpty { Delayed { LoadingState("Preparing the documents…") }.background(Palette.surface) } }
        .task(id: documents) {
            let new = await DocumentPreview.previews(of: documents, reusing: previews)
            guard !Task.isCancelled else { return }
            expanded = expanded.filter { documents.indices.contains($0.key) }.mapValues { DocumentPreview(documents[$0.id], id: $0.id, lineCount: DocumentPreview.longLineCount) }
            previews = new
        }
        .accessibilityLabel("Documents")
    }

    private var copiedText: String? {
        let selected = selection.rows.filter(documents.indices.contains).map { documents[$0] }
        return selected.isEmpty ? nil : selected.joined(separator: "\n")
    }

    private var rows: Binding<Set<Int>> {
        Binding { Set(selection.rows) } set: { new in
            let rows = IndexSet(new)
            guard rows != selection.rows else { return }
            selection = GridSelection(rows: rows, cell: rows.first.map { GridCell(row: $0, column: selection.cell?.column ?? 0) })
        }
    }

    private func expand(_ id: Int) {
        if expanded.removeValue(forKey: id) == nil, documents.indices.contains(id) { expanded[id] = DocumentPreview(documents[id], id: id, lineCount: DocumentPreview.longLineCount) }
    }
}

private struct DocumentRow: View {
    let preview: DocumentPreview
    let number: Int
    let status: GridRowStatus?
    let expand: (Int) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.small) {
            HStack(spacing: Spacing.xSmall) {
                if let status { Image(systemName: status.symbol).font(.system(size: 10, weight: .semibold)).rowForeground(status.color).accessibilityHidden(true) }
                Text(number.formatted()).font(.system(size: 10.5).monospacedDigit()).rowForeground(Palette.textSecondary)
            }
            .frame(minWidth: 40, minHeight: 17, alignment: .trailing)
            // The grid paints the whole row, but over so many lines that would be all there is to see.
            Rectangle().fill(status?.color.color ?? .clear).frame(width: 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                DocumentText(text: preview.text).font(Typography.dataFont).lineSpacing(3).strikethrough(status == .deleted).opacity(status == .deleted ? 0.6 : 1).fixedSize(horizontal: false, vertical: true)
                if !preview.isWhole {
                    if let count = preview.hiddenLineCount {
                        Button("Show \(count.formatted()) more \(count == 1 ? "line" : "lines")") { expand(preview.id) }
                            .buttonStyle(.plain)
                            .rowForeground(.link)
                            .font(.system(size: 11.5))
                    } else {
                        Text("This is only the start of a very long document.").font(.system(size: 11.5)).rowForeground(Palette.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Spacing.small)
        .padding(.trailing, Spacing.medium)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Document \(number.formatted())\(status.map { ", \($0.name)" } ?? "")")
    }
}

/// The colours of the syntax are part of the text, so over the accent colour of a selected row it goes without them.
private struct DocumentText: View {
    @Environment(\.backgroundProminence) private var prominence
    let text: AttributedString
    var body: some View { if prominence == .increased { Text(String(text.characters)).foregroundStyle(.primary) } else { Text(text) } }
}

extension GridRowStatus {
    var symbol: String {
        switch self {
        case .inserted: "plus"
        case .edited: "pencil"
        case .deleted: "minus"
        }
    }

    var color: ThemeColor {
        switch self {
        case .inserted: Palette.success
        case .edited: Palette.warning
        case .deleted: Palette.danger
        }
    }

    var name: String {
        switch self {
        case .inserted: "New"
        case .edited: "Edited"
        case .deleted: "Deleted"
        }
    }
}
