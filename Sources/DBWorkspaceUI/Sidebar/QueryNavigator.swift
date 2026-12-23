import DBCore
import DBDesign
import DBStore
import SwiftUI

/// Queries that the user saved (QRY-4). One click shows a query, and two keep its tab.
struct QueryNavigator: View {
    @Environment(WorkspaceModel.self) private var workspace
    @State private var filter = ""
    @State private var deleting: SavedQuery?

    private var list: SavedQueryList { workspace.context.queries }

    var body: some View {
        VStack(spacing: Spacing.small) {
            SearchField(text: $filter, prompt: "Filter queries")
                .padding(.horizontal, Spacing.medium)
                .disabled(list.queries.value?.isEmpty ?? true)
            content.frame(maxHeight: .infinity)
        }
        .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, presenting: deleting) { query in
            Button("Delete query", role: .destructive) { workspace.delete(query) }
        } message: { _ in
            Text("This cannot be undone.")
        }
    }

    @ViewBuilder private var content: some View {
        if let queries = list.queries.value {
            let query = filter.trimmingCharacters(in: .whitespaces)
            let found = query.isEmpty ? queries.map { ($0, nil) } : FuzzyMatcher.rank(queries, query: query) { $0.name }.map { ($0.item, $0.match) }
            if !found.isEmpty {
                rows(found)
            } else if queries.isEmpty {
                EmptyState("No saved queries", message: "Save the query of a tab with \(WorkspaceCommand.saveChanges.keys).", symbol: "bookmark", actionTitle: "New query") { workspace.perform(.newQuery) }
            } else {
                EmptyState("No matches", message: "No name matches “\(query)”.", symbol: "magnifyingglass", actionTitle: "Clear filter") { filter = "" }
            }
        } else if let failure = list.queries.failure {
            ErrorState("Could not load the queries", message: failure.message, detail: failure.detail, retry: list.load)
        } else {
            Delayed { LoadingState() }
        }
    }

    private func rows(_ queries: [(query: SavedQuery, match: FuzzyMatch?)]) -> some View {
        List(selection: selection) {
            ForEach(queries, id: \.query.id) { item in
                VStack(alignment: .leading, spacing: 2) {
                    (item.match.map { Text($0.highlighted(item.query.name)) } ?? Text(item.query.name)).font(.system(size: 12.5))
                    Text(item.query.text.shortened(to: 100)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.vertical, 3)
                .help(item.query.text.shortened(to: 400))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.query.name)
                .tag(item.query.id)
            }
        }
        .sidebarList()
        .contextMenu(forSelectionType: SavedQuery.ID.self) { ids in
            if let query = list.query(ids.first) {
                Button("Open in new tab") { workspace.open(query) }
                Button("Copy text") { workspace.context.services.clipboard.copy(query.text) }
                Divider()
                Button("Rename…") { workspace.rename(query) }
                Button("Delete…", role: .destructive) { deleting = query }
            }
        } primaryAction: { ids in
            if let query = list.query(ids.first) { workspace.open(query) }
        }
        .onDeleteCommand { deleting = list.query(selection.wrappedValue) }
        .accessibilityLabel("Saved queries")
    }

    /// The query of the tab in front.
    private var selection: Binding<SavedQuery.ID?> {
        Binding { workspace.selectedTab?.query?.savedID } set: { id in
            if let query = list.query(id) { workspace.open(query, isPreview: true) }
        }
    }
}
