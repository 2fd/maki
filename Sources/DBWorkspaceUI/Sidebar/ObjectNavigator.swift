import DBCore
import DBDesign
import SwiftUI

/// Tables, views and collections of the current schema. One click shows an object, and two keep its tab (WIN-3, WIN-4).
struct ObjectNavigator: View {
    @Environment(WorkspaceModel.self) private var workspace
    @State private var filter = ""
    /// Only when there are several: one is always the object of the tab in front.
    @State private var selected: Set<ObjectRef> = []

    private var catalog: SchemaCatalog { workspace.catalog }
    private var plural: String { workspace.connection.engine.objectNoun.plural.lowercased() }

    var body: some View {
        VStack(spacing: Spacing.small) {
            SearchField(text: $filter, prompt: "Filter \(plural)")
                .padding(.horizontal, Spacing.medium)
                .disabled(catalog.objects.value?.isEmpty ?? true)
            content.frame(maxHeight: .infinity)
        }
    }

    @ViewBuilder private var content: some View {
        if let objects = catalog.objects.value {
            let sections = ObjectSection.sections(of: objects, filter: filter)
            if !sections.isEmpty {
                list(sections)
            } else if objects.isEmpty, workspace.hasNoDatabase {
                EmptyState("No database selected", message: "Choose one to see its \(plural).", symbol: "cylinder", actionTitle: "Choose a database…") { workspace.perform(.switchDatabase) }
            } else if objects.isEmpty {
                EmptyState("No \(plural)", message: catalog.schema.map { "The \(workspace.connection.schemaNoun.singular.lowercased()) “\($0)” is empty." }, symbol: "tray")
            } else {
                EmptyState("No matches", message: "No name matches “\(filter)”.", symbol: "magnifyingglass", actionTitle: "Clear filter") { filter = "" }
            }
        } else if case .failed = workspace.link.status {
            // The middle of the window says why.
            EmptyState(workspace.connection.isFile ? "The file is not open" : "Not connected", symbol: "bolt.horizontal")
        } else if let failure = catalog.objects.failure {
            ErrorState("Could not load the \(plural)", message: failure.message, detail: failure.detail) { catalog.reload() }
        } else {
            Delayed { LoadingState("Loading \(plural)…") }
        }
    }

    private func list(_ sections: [ObjectSection]) -> some View {
        List(selection: selection) {
            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { ObjectRow(item: $0).tag($0.object.ref) }
                } header: {
                    HStack {
                        Text(section.kind.plural)
                        Spacer()
                        Text(section.items.count.formatted()).monospacedDigit()
                    }
                    .font(Typography.labelFont)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.trailing, 13)
                }
            }
        }
        .sidebarList()
        .environment(\.defaultMinListRowHeight, Metrics.rowHeight)
        .contextMenu(forSelectionType: ObjectRef.self) { objects in
            if objects.count == 1, let object = objects.first {
                Button("Open in new tab") { workspace.open(object, isPreview: false) }
                Button("Show structure") {
                    workspace.open(object, isPreview: false)
                    workspace.perform(.showStructure)
                }
                Divider()
                Button("Copy name") { workspace.context.services.clipboard.copy(object.qualifiedName) }
            }
            if !objects.isEmpty, workspace.transfers.services != nil {
                Button(objects.count == 1 ? "Dump…" : "Dump \(objects.count.formatted()) \(plural)…") { workspace.askForDump(of: Array(objects)) }.disabled(!workspace.canPerform(.dump))
                Divider()
            }
            Button("Refresh") { catalog.reload() }
        } primaryAction: { objects in
            if objects.count == 1, let object = objects.first { workspace.open(object, isPreview: false) }
        }
        .onChange(of: workspace.selectedTabID) { selected = [] }
        .accessibilityLabel(workspace.connection.engine.objectNoun.plural)
    }

    /// The object of the tab in front, or several that the user selected to do something with all of them.
    private var selection: Binding<Set<ObjectRef>> {
        Binding {
            if selected.count > 1 { return selected }
            return if case .table(let table)? = workspace.selectedTab?.content { [table.object] } else { [] }
        } set: { objects in
            selected = objects.count > 1 ? objects : []
            if objects.count == 1, let object = objects.first { workspace.open(object, isPreview: true) }
        }
    }
}

struct ObjectSection: Identifiable {
    struct Item: Identifiable {
        let object: ObjectInfo
        let match: FuzzyMatch?
        var id: ObjectRef { object.ref }
    }

    let kind: ObjectKind
    let items: [Item]
    var id: ObjectKind { kind }

    /// By kind, in the order in which they are used most. With a filter, the best matches go first.
    static func sections(of objects: [ObjectInfo], filter: String) -> [ObjectSection] {
        let query = filter.trimmingCharacters(in: .whitespaces)
        let items = query.isEmpty ? objects.map { Item(object: $0, match: nil) }
            : FuzzyMatcher.rank(objects, query: query) { $0.ref.name }.map { Item(object: $0.item, match: $0.match) }
        let groups = Dictionary(grouping: items) { $0.object.ref.kind }
        return [ObjectKind.table, .collection, .view, .materializedView, .foreignTable].compactMap { kind in groups[kind].map { ObjectSection(kind: kind, items: $0) } }
    }
}

extension ObjectInfo {
    /// `~1.1K`. The planner guesses it, and next to the names nothing else would say so.
    var rowsText: String? { estimatedRows.flatMap { $0 < 0 ? nil : "~\($0.formatted(.number.notation(.compactName)))" } }
}

private struct ObjectRow: View {
    let item: ObjectSection.Item

    var body: some View {
        let object = item.object
        HStack(spacing: 6) {
            Label {
                (item.match.map { Text($0.highlighted(object.ref.name)) } ?? Text(object.ref.name)).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: object.ref.kind.symbol)
            }
            Spacer(minLength: Spacing.xSmall)
            if let rows = object.rowsText {
                Text(rows).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12.5))
        .help(tooltip(object))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(object.ref.name), \(object.ref.kind.noun)")
        .accessibilityValue(object.estimatedRows.map { "About \($0.formatted()) rows" } ?? "")
    }

    private func tooltip(_ object: ObjectInfo) -> String {
        let facts = [object.estimatedRows.map { "about \($0.formatted()) rows" }, object.sizeBytes.map { Int64($0).formatted(.byteCount(style: .file)) }].compactMap(\.self)
        return [object.ref.qualifiedName, facts.joined(separator: ", "), object.comment ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
