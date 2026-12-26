import DBCore
import DBDesign
import DBStore
import SwiftUI
import UniformTypeIdentifiers

/// The saved connections by group, with their search field.
struct ConnectionList: View {
    @Bindable var model: ConnectionsModel

    var body: some View {
        VStack(spacing: 0) {
            if !model.repository.all.isEmpty {
                SearchField(text: $model.searchText, prompt: "Search connections", isFocusedOnAppear: true,
                            onMove: { model.moveSelection(by: $0 == .up ? -1 : 1) }, onSubmit: { model.open(model.selection) })
                    .padding(Spacing.medium)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.surface)
        .overlay(alignment: .bottom) { if let notice = model.notice { NoticeCapsule(text: notice) } }
        .animation(.default, value: model.notice)
    }

    @ViewBuilder private var content: some View {
        let sections = model.sections
        if !sections.isEmpty {
            list(sections)
        } else if !model.repository.all.isEmpty {
            EmptyState("No connections match “\(model.searchText)”", message: "The search looks at names, hosts, databases, groups and services.",
                       symbol: "magnifyingglass", actionTitle: "Clear search") { model.searchText = "" }
        } else {
            switch model.repository.state {
            case .idle, .loading: LoadingState("Loading connections…")
            case .failed(let error):
                ErrorState("Could not load your connections", message: error.localizedDescription) { Task { await model.load() } }
            case .loaded:
                EmptyState("No connections yet", message: "Create one, paste the connection string from your hosting provider, or drop a database file or your .env file.",
                           symbol: "cylinder.split.1x2")
            }
        }
    }

    private func list(_ sections: [ConnectionsModel.Section]) -> some View {
        List(selection: $model.selection) {
            ForEach(sections) { section in
                // One group of connections without a group needs no title.
                if section.group == nil, sections.count == 1 {
                    rows(section)
                } else {
                    Section(section.group ?? "No group") { rows(section) }
                }
            }
            .listSectionSeparator(.hidden)
            .listRowSeparator(.hidden)
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: ConnectionConfig.ID.self) { ids in
            if let id = ids.first, let connection = model.repository.connection(id) { ConnectionMenu(connection: connection, model: model) }
        } primaryAction: { ids in
            model.open(ids.first)
        }
        .onDeleteCommand { if let id = model.selection { model.delete(id) } }
        // For the Edit menu, when the list has the focus.
        .onPasteCommand(of: [.plainText]) { _ in model.pasteConnectionString() }
    }

    private func rows(_ section: ConnectionsModel.Section) -> some View {
        ForEach(section.connections) { ConnectionRow(connection: $0, isSelected: $0.id == model.selection) }
            .onMove(perform: model.canReorder ? { model.move($0, to: $1, in: section) } : nil)
    }
}

private struct ConnectionMenu: View {
    let connection: ConnectionConfig
    let model: ConnectionsModel

    var body: some View {
        Button("Open", systemImage: "arrow.up.forward.square") { model.open(connection.id) }
        Button("Edit", systemImage: "pencil") { model.edit(connection.id) }
        Button("Duplicate", systemImage: "plus.square.on.square") { Task { await model.duplicate(connection.id) } }
        Divider()
        Menu("CLI mode", systemImage: "terminal") {
            ForEach(AgentAction.allCases, id: \.self) { action in
                // What it cannot have is not there, as nothing in a submenu says why.
                choice(action.displayName, systemImage: action.symbol, AgentPermission.allCases.filter { $0 <= connection.agentLimit(of: action) },
                       of: connection.agentAccess[action], name: \.displayName) { await model.setPermission($0, for: action, of: $1) }
            }
        }
        choice("Safe mode", systemImage: "shield", SafeMode.allCases, of: connection.safeMode, name: \.displayName, set: model.setSafeMode)
        Divider()
        Button("Copy connection string", systemImage: "doc.on.doc") { model.copyConnectionString(connection.id) }
        if connection.hasSecrets {
            Button("Copy with \(connection.serviceKind.secretName)…", systemImage: "key") { model.copyConnectionStringWithPassword(connection.id) }
        }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) { model.delete(connection.id) }
    }

    /// A submenu with a mark in the current value.
    private func choice<Value: Hashable & Sendable>(_ title: String, systemImage: String, _ options: [Value], of current: Value, name: KeyPath<Value, String>,
                                         set: @escaping @MainActor (Value, ConnectionConfig.ID) async -> Void) -> some View {
        Picker(title, systemImage: systemImage, selection: Binding { current } set: { new in Task { await set(new, connection.id) } }) {
            ForEach(options, id: \.self) { Text($0[keyPath: name]).tag($0) }
        }
        .pickerStyle(.menu)
    }
}

private struct NoticeCapsule: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "checkmark.circle")
            .font(.system(size: 12))
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(.regularMaterial, in: .capsule)
            .overlay { Capsule().strokeBorder(Palette.separator) }
            .padding(Spacing.medium)
            .transition(.opacity)
            .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}
