import DBCore
import DBDesign
import SwiftUI

/// The keys of Redis or Memcached (WIN-3, KV-1, KV-3): a search that the server does, and what it found so far as a tree.
struct KeyNavigator: View {
    @Environment(WorkspaceModel.self) private var workspace
    private var keys: KeyBrowserModel { workspace.context.keys }

    var body: some View {
        @Bindable var keys = keys
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                SearchField(text: $keys.text, prompt: keys.isListingRefused ? "Exact key" : "Find keys, such as user:*", onSubmit: keys.runSearch)
                if keys.isSearchPending {
                    Text("Press ↩ to search the server").font(.system(size: 11)).foregroundStyle(Palette.textSecondary).padding(.leading, Spacing.small)
                }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.bottom, Spacing.small)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            KeyListFooter()
        }
    }

    @ViewBuilder private var content: some View {
        if let tree = keys.tree {
            if !tree.roots.isEmpty {
                KeyList()
            } else if !keys.isComplete {
                if keys.isLoading { LoadingState("Searching…", cancel: keys.stop) } else {
                    EmptyState("Nothing found yet", message: "There are more keys to look at.", symbol: "magnifyingglass", actionTitle: "Go on", action: keys.loadMore)
                }
            } else {
                nothing
            }
        } else if let failure = keys.failure {
            if case .failed = workspace.link.status {
                // The middle of the window says why.
                EmptyState("Not connected", symbol: "bolt.horizontal")
            } else {
                ErrorState("Could not load the keys", message: failure.message, detail: failure.detail, retry: keys.reload)
            }
        } else if case .failed = workspace.link.status {
            EmptyState("Not connected", symbol: "bolt.horizontal")
        } else if keys.isLoading {
            Delayed { LoadingState("Loading keys…", cancel: keys.stop) }
        } else {
            EmptyState("Keys not loaded", symbol: "key", actionTitle: "Load keys", action: keys.reload)
        }
    }

    @ViewBuilder private var nothing: some View {
        let clear = { keys.text = "" }
        if keys.isListingRefused, keys.search.isEmpty {
            EmptyState("Keys cannot be listed", message: "This server does not allow it. Type the exact name of a key and press ↩.", symbol: "key.slash")
        } else if keys.isListingRefused {
            EmptyState("Key not found", message: "There is no key called “\(keys.search)”. This server only finds exact names.", symbol: "magnifyingglass", actionTitle: "Clear search", action: clear)
        } else if !keys.search.isEmpty {
            EmptyState("No matches", message: "No key \(keys.pattern == keys.search ? "matches" : "contains") “\(keys.search)”.", symbol: "magnifyingglass", actionTitle: "Clear search", action: clear)
        } else {
            EmptyState("No keys", message: workspace.link.database.map { "Database \($0) is empty." } ?? "The server is empty.", symbol: "tray")
        }
    }
}

// MARK: - List

private struct KeyList: View {
    @Environment(WorkspaceModel.self) private var workspace
    @State private var width: CGFloat = 0

    private var keys: KeyBrowserModel { workspace.context.keys }
    private var columns: KeyColumns { KeyColumns(width: width, hasTypes: workspace.connection.engine == .redis) }

    var body: some View {
        List(selection: selection) {
            Section {
                // Every element is one view, or the list would build all of them to know how many there are.
                ForEach(keys.rows) { KeyListRow(row: $0, columns: columns) }
            } header: {
                header
            }
        }
        .sidebarList()
        .environment(\.defaultMinListRowHeight, Metrics.rowHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contextMenu(forSelectionType: KeyTree.Node.ID.self) { menu(for: $0.first) } primaryAction: { ids in
            switch ids.first {
            case .key(let id)?: if let key = keys.key(id) { workspace.open(key) }
            case .group(let path)?: keys.toggle(path)
            case nil: break
            }
        }
        .onKeyPress(.rightArrow) { move(expanding: true) }
        .onKeyPress(.leftArrow) { move(expanding: false) }
        .onDeleteCommand {
            if case .key(let id)? = selection.wrappedValue, let key = keys.key(id), workspace.canChangeKeys { workspace.ask(.delete, about: key) }
        }
        .copyable(copiedName.map { [$0] } ?? [])
        .accessibilityLabel("Keys")
    }

    /// A group, or the key of the tab in front.
    private var selection: Binding<KeyTree.Node.ID?> {
        Binding { keys.selectedGroup.map { .group($0) } ?? (workspace.selectedTab?.key?.key.id).map { .key($0) } } set: { new in
            switch new {
            case .key(let id)?:
                keys.selectedGroup = nil
                if let key = keys.key(id) { workspace.open(key, isPreview: true) }
            case .group(let path)?: keys.selectedGroup = path
            case nil: keys.selectedGroup = nil
            }
        }
    }

    /// As in every tree: right opens a group, and left closes it or goes to the one above.
    private func move(expanding: Bool) -> KeyPress.Result {
        guard let selected = selection.wrappedValue else { return .ignored }
        if case .group(let path) = selected, keys.expandedGroups.contains(path) != expanding {
            keys.toggle(path)
            return .handled
        }
        guard !expanding, let index = keys.rows.firstIndex(where: { $0.id == selected }), let parent = keys.rows[..<index].last(where: { $0.level < keys.rows[index].level }) else { return .ignored }
        selection.wrappedValue = parent.id
        return .handled
    }

    private var copiedName: String? { if case .key(let id)? = selection.wrappedValue { keys.key(id)?.name } else { nil } }

    private var header: some View {
        HStack(spacing: Spacing.small) {
            Text(keys.search.isEmpty ? "Keys" : "Matches").frame(maxWidth: .infinity, alignment: .leading)
            if columns.showsExpiry { Text("Expires").frame(width: KeyColumns.expiryWidth, alignment: .trailing) }
            if columns.showsSize { Text("Size").frame(width: KeyColumns.sizeWidth, alignment: .trailing) }
        }
        .font(Typography.labelFont)
        .foregroundStyle(Palette.textSecondary)
        // The rows of a sidebar end before its header does.
        .padding(.trailing, 18)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func menu(for id: KeyTree.Node.ID?) -> some View {
        let clipboard = workspace.context.services.clipboard
        switch id {
        case .key(let id)?:
            if let key = keys.key(id) {
                Button("Open in new tab") { workspace.open(key) }
                Button("Copy name") { clipboard.copy(key.name) }
                Divider()
                Group {
                    if workspace.connection.engine == .redis { Button("Rename…") { workspace.ask(.rename, about: key) } }
                    Button("Set expiration…") { workspace.ask(.expiration, about: key) }
                    Button("Delete…", role: .destructive) { workspace.ask(.delete, about: key) }
                }
                .disabled(!workspace.canChangeKeys)
                Divider()
            }
        case .group(let path)?:
            Button("Find all under “\(path.shortened(to: 40)):”") { keys.search(in: path) }
            Button("Copy pattern") { clipboard.copy("\(path):*") }
            Divider()
        case nil: EmptyView()
        }
        Button("Refresh", action: keys.reload)
    }
}

/// What fits next to the names. The names are what people look for, so the rest leaves first.
struct KeyColumns: Equatable {
    static let expiryWidth: CGFloat = 44, sizeWidth: CGFloat = 50, typeWidth: CGFloat = 38
    /// Enough for names such as `config:maintenance`.
    private static let nameWidth: CGFloat = 160
    /// The margins of the list, the arrow of a group and the space after it.
    private static let marginWidth: CGFloat = 63

    let showsExpiry: Bool, showsSize: Bool, hasTypes: Bool

    init(width: CGFloat, hasTypes: Bool) {
        let room = width - Self.marginWidth - (hasTypes ? Self.typeWidth : 17) - Self.nameWidth
        showsExpiry = room >= Self.expiryWidth + Spacing.small
        showsSize = room >= Self.expiryWidth + Self.sizeWidth + 2 * Spacing.small
        self.hasTypes = hasTypes
    }
}

private struct KeyListRow: View {
    @Environment(WorkspaceModel.self) private var workspace
    let row: KeyTree.Row
    let columns: KeyColumns

    var body: some View {
        HStack(spacing: 2) {
            disclosure
            if case .group(let path) = row.id {
                GroupRow(title: row.node.title, count: row.node.keyCount, isComplete: keys.isComplete, isExpanded: keys.expandedGroups.contains(path)) { keys.toggle(path) }
            } else if let key = row.node.key {
                KeyRow(title: row.node.title, key: key, columns: columns)
            }
        }
        .padding(.leading, CGFloat(row.level) * 14)
    }

    private var keys: KeyBrowserModel { workspace.context.keys }

    @ViewBuilder private var disclosure: some View {
        if case .group(let path) = row.id {
            Button { keys.toggle(path) } label: {
                Image(systemName: "chevron.forward").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(keys.expandedGroups.contains(path) ? 90 : 0)).foregroundStyle(.secondary)
                    .frame(width: 12, height: 16).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        } else {
            Color.clear.frame(width: 12, height: 1).accessibilityHidden(true)
        }
    }
}

private struct GroupRow: View {
    let title: String
    let count: Int
    let isComplete: Bool
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Label { Text(title.isEmpty ? "(empty)" : title).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "folder") }
            Spacer(minLength: Spacing.xSmall)
            // The plus says that the server may have more. The noun, that it is not a size as in the rows of the keys.
            Text(isComplete ? count.counted(("key", "keys")) : "\(count.formatted())+ keys").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
        .font(.system(size: 12.5))
        .padding(.trailing, Spacing.xSmall)
        .help(explanation)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), group")
        .accessibilityValue("\(isExpanded ? "Expanded" : "Collapsed"), \(explanation)")
        .accessibilityAction(named: isExpanded ? "Collapse" : "Expand", toggle)
    }

    private var explanation: String {
        let keys = count.counted(("key", "keys"))
        return isComplete ? keys : "\(keys) among the loaded ones. The server may have more."
    }
}

private struct KeyRow: View {
    let title: String
    let key: LoadedKey
    let columns: KeyColumns

    var body: some View {
        HStack(spacing: Spacing.small) {
            HStack(spacing: 6) {
                if columns.hasTypes { KeyTypeBadge(type: key.info.type, width: KeyColumns.typeWidth) } else { Image(systemName: "key").font(.system(size: 11)).foregroundStyle(.secondary) }
                Text(title.isEmpty ? "(empty)" : title).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if columns.showsExpiry { ExpiryText(expiry: key.expiry, style: .compact).frame(width: KeyColumns.expiryWidth, alignment: .trailing) }
                if columns.showsSize { Text(key.info.sizeBytes?.sizeText ?? "–").frame(width: KeyColumns.sizeWidth, alignment: .trailing) }
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.trailing, Spacing.xSmall)
        .help([key.name, facts].joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(key.name), \(key.info.type.noun)")
        .accessibilityValue(facts)
    }

    private var facts: String {
        [ExpiryText.text(key.expiry, .sentence, at: .now), key.info.sizeBytes?.sizeText].compactMap(\.self).joined(separator: ", ")
    }
}

// MARK: - Footer

/// How much of the server is in the list, and how to go on.
private struct KeyListFooter: View {
    @Environment(WorkspaceModel.self) private var workspace

    private var keys: KeyBrowserModel { workspace.context.keys }

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            if let failure = keys.failure, keys.tree != nil {
                FailureBanner(title: "Could not load the keys", failure: failure, retry: keys.canLoadMore ? keys.loadMore : keys.reload)
                Hairline()
            }
            progress
            HStack(spacing: Spacing.xSmall) {
                Text(keys.summary).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.tail).help(keys.explanation)
                Spacer(minLength: Spacing.xSmall)
                buttons
            }
            .font(.system(size: 11).monospacedDigit())
            .padding(.leading, Spacing.medium)
            .padding(.trailing, Spacing.xSmall)
            .frame(height: Metrics.barHeight)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Loaded keys")
    }

    @ViewBuilder private var progress: some View {
        if keys.isLoading, keys.tree != nil {
            Group {
                if let total = keys.total, keys.search.isEmpty { ProgressView(value: Double(min(keys.count, total)), total: Double(max(total, 1))) } else { ProgressView() }
            }
            .progressViewStyle(.linear)
            .controlSize(.mini)
            .padding(.horizontal, Spacing.medium)
            .padding(.top, 6)
            .accessibilityLabel("Loading keys")
        }
    }

    @ViewBuilder private var buttons: some View {
        if keys.isLoading, keys.tree != nil {
            Button("Stop", action: keys.stop).buttonStyle(.bar)
        } else if keys.canLoadMore {
            Menu("Load more") {
                Button("Load \(KeyBrowserModel.pageSize.formatted()) more", action: keys.loadMore)
                Button(keys.search.isEmpty ? "Load all, up to \(KeyBrowserModel.maximumKeys.formatted())" : "Find all, up to \(KeyBrowserModel.maximumKeys.formatted())", action: keys.loadAll)
            } primaryAction: {
                keys.loadMore()
            }
            .menuStyle(.button)
            .buttonStyle(.bar)
            .fixedSize()
        }
        Group {
            if workspace.connection.engine == .memcached { CommandButton(.showStatistics) }
            Button("Refresh keys", systemImage: "arrow.clockwise", action: keys.reload).help("Refresh keys").disabled(keys.isLoading)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bar)
    }
}

extension KeyBrowserModel {
    func toggle(_ group: String) { if expandedGroups.remove(group) == nil { expandedGroups.insert(group) } }

    /// `1,000 of 12,345 keys`, `12 matches so far`
    var summary: String {
        guard tree != nil else { return "" }
        if isListingRefused { return count == 0 ? "" : "Exact match" }
        if !search.isEmpty { return "\(count.counted(("match", "matches")))\(isComplete ? "" : " so far")" }
        if isComplete { return count.counted(("key", "keys")) }
        return total.map { "\(count.formatted()) of \(max($0, count).formatted()) keys" } ?? "\(count.counted(("key", "keys"))) so far"
    }

    var explanation: String {
        if isComplete { return "" }
        if count >= Self.maximumKeys { return "This is as many as the list shows. Search to find others." }
        return "The groups and their numbers only count the keys that are loaded."
    }
}

extension WorkspaceModel {
    var canChangeKeys: Bool { connection.safeMode != .readOnly }
}
