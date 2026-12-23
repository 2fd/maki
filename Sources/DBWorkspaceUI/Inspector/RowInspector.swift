import DBCore
import DBDesign
import SwiftUI

/// The selected row as a vertical form (WIN-6). It knows nothing about tables, so a query result can use it too, without `actions`.
struct RowInspector: View {
    /// Without them, the row is only read.
    struct Actions {
        /// Takes in what is typed in a field.
        let commit: (_ field: Int) -> Void
        /// A value that was chosen, not typed.
        let set: (_ input: GridInput, _ field: Int) -> Void
        let revert: (_ field: Int) -> Void
    }

    let row: InspectedRow?
    /// To say why there is no row to show.
    var selectedCount = 0
    /// The field to bring into view: the column with the focus in the grid.
    var focusedField: Int?
    /// What a row is: a document, a member of a set.
    var noun = "Row"
    let drafts: FieldDrafts
    let clipboard: any Clipboard
    var actions: Actions?

    @State private var filter = ""
    @State private var expanded: Int?

    /// With fewer fields, a filter is only one more thing to read.
    private static let filterableCount = 12

    init(row: InspectedRow?, selectedCount: Int = 0, focusedField: Int? = nil, noun: String = "Row", drafts: FieldDrafts, clipboard: any Clipboard, expandedField: Int? = nil, actions: Actions? = nil) {
        self.row = row
        self.selectedCount = selectedCount
        self.focusedField = focusedField
        self.noun = noun
        self.drafts = drafts
        self.clipboard = clipboard
        self.actions = actions
        _expanded = State(initialValue: expandedField)
    }

    var body: some View {
        Group {
            if let row {
                VStack(spacing: 0) {
                    if let expanded, let field = row.fields.first(where: { $0.index == expanded }) {
                        ExpandedField(field: field) { self.expanded = nil }
                    } else {
                        header(row)
                        Hairline()
                        form(row)
                    }
                }
            } else if selectedCount > 1 {
                EmptyState("\(selectedCount.formatted()) \(noun.lowercased())s selected", message: "Select one to see its fields.", symbol: "rectangle.stack")
            } else {
                EmptyState("No \(noun.lowercased()) selected", message: "Select one to see its fields.", symbol: "rectangle.and.hand.point.up.left")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }

    private func header(_ row: InspectedRow) -> some View {
        VStack(spacing: Spacing.small) {
            HStack(spacing: Spacing.small) {
                Text("\(noun) \(row.number.formatted())").font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(Palette.text)
                switch row.status {
                case .inserted: Badge("New", tone: .success)
                case .edited: Badge("Edited", tone: .warning)
                case .deleted: Badge("Deleted", tone: .danger)
                case nil: EmptyView()
                }
                Spacer(minLength: 0)
            }
            .frame(height: 18)
            if row.fields.count > Self.filterableCount { SearchField(text: $filter, prompt: "Filter fields") }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, 7)
        .background(Palette.surfaceBar)
    }

    private func form(_ row: InspectedRow) -> some View {
        let query = row.fields.count > Self.filterableCount ? filter.trimmingCharacters(in: .whitespaces) : ""
        let fields = query.isEmpty ? row.fields : row.fields.filter { $0.column.name.localizedStandardContains(query) }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Spacing.large) {
                    ForEach(fields) { field in
                        FieldView(field: field, drafts: drafts, clipboard: clipboard, actions: actions) { expanded = field.index }
                    }
                }
                .padding(Spacing.medium)
            }
            .overlay { if fields.isEmpty { EmptyState("No matches", message: "No field matches “\(query)”.", symbol: "magnifyingglass") } }
            .onChange(of: focusedField) { _, field in
                if let field { proxy.scrollTo(field) }
            }
        }
    }
}

/// One value in the whole panel, to read long texts, JSON and bytes.
private struct ExpandedField: View {
    let field: InspectedField
    let close: () -> Void

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            Button(action: close) { Label("Fields", systemImage: "chevron.backward") }.buttonStyle(.bar).keyboardShortcut(.cancelAction).help("Back to all the fields")
            Spacer(minLength: Spacing.xSmall)
            Text(field.column.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Text(field.column.typeName).font(.system(size: 11)).foregroundStyle(Palette.textSecondary).lineLimit(1).layoutPriority(-1)
        }
        .padding(.leading, 6)
        .padding(.trailing, Spacing.medium)
        .frame(height: 32)
        .background(Palette.surfaceBar)
        Hairline()
        ValueViewer(field.value)
    }
}
