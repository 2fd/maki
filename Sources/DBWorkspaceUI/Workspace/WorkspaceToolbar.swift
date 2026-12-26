import DBCore
import DBDesign
import SwiftUI

/// The toolbar of the window (WIN-2). Its pieces are views, so that they can be drawn without a window.
struct WorkspaceToolbar: ToolbarContent {
    let workspace: WorkspaceModel
    /// For the address, which is the only piece that can be cut.
    let addressWidth: CGFloat

    var body: some ToolbarContent {
        // It is text and not a button, so it does not get the glass of one.
        ToolbarItem(placement: .navigation) { ConnectionHeading(addressWidth: addressWidth) }.sharedBackgroundVisibility(.hidden)
        // The title of the window would push the rest to the end, but the heading takes its place. A flexible ToolbarSpacer does not grow here.
        ToolbarItem(placement: .principal) { Spacer() }.sharedBackgroundVisibility(.hidden)
        // Without a connection there is nothing to choose, and the item would be an empty piece of glass.
        if workspace.canChooseDatabase || workspace.catalog.schema != nil { ToolbarItem(placement: .primaryAction) { LocationMenus() } }
        ToolbarItemGroup(placement: .primaryAction) {
            CommandButton(.newQuery)
            ReloadButton()
            if workspace.selectedTab?.query != nil { RunButton() } else if !workspace.connection.engine.isKeyValue { FilterButton() }
            SaveButton()
        }
        ToolbarItem(placement: .primaryAction) { CommandButton(.toggleInspector) }
    }
}

/// Which connection this is, in place of the title of the window: name, environment, permissions, the danger of its CLI mode and state, with the address below.
struct ConnectionHeading: View {
    @Environment(WorkspaceModel.self) private var workspace
    let addressWidth: CGFloat

    /// What is left of the window after the other pieces of the toolbar.
    nonisolated static func addressWidth(inWindowOf width: CGFloat) -> CGFloat { min(max(width - 860, 150), 420) }

    var body: some View {
        let connection = workspace.connection, address = connection.windowSubtitle
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: Spacing.small) {
                Text(connection.name).font(.headline).lineLimit(1)
                EnvironmentBadge(connection.environment)
                AccessBadge()
                if connection.agentAccess.isDangerous { DangerousBadge() }
                ConnectionStatusMenu()
            }
            .fixedSize()
            if !address.isEmpty {
                // The end of a name says the region and the provider, and its start says which server.
                Text(address).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: addressWidth, alignment: .leading).help(address)
            }
        }
        .padding(.horizontal, Spacing.xSmall)
    }
}

/// What the server lets the user do (WIN-10). Nothing until it says it.
struct AccessBadge: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        if let access = workspace.link.access {
            StatusPill(access.title, tone: access.tone, symbol: access.symbol)
                .help(help(access))
                .accessibilityLabel("Permissions: \(access.title)")
        }
    }

    private func help(_ access: UserAccess) -> String {
        guard access == .readOnly, workspace.connection.safeMode == .confirmWrites else { return access.explanation }
        return "\(access.explanation) So the safe mode is off."
    }
}

extension UserAccess {
    var title: String {
        switch self {
        case .readOnly: "Read-only"
        case .readWrite: "Read & write"
        case .administrator: "Admin"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .readOnly: "eye"
        case .readWrite: "pencil"
        case .administrator: "key"
        }
    }

    fileprivate var tone: Tone {
        switch self {
        case .readOnly: .info
        case .readWrite: .neutral
        case .administrator: .warning
        }
    }

    fileprivate var explanation: String {
        switch self {
        case .readOnly: "The server lets this user read, and nothing else."
        case .readWrite: "The server lets this user change data or create objects, at least in some places."
        case .administrator: "This user can change everything in the server, also what other users can do."
        }
    }
}

/// Database and schema (WIN-2). Menus and not pickers: a picker is as wide as its longest option.
struct LocationMenus: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        let catalog = workspace.catalog, database = workspace.link.database
        HStack(spacing: Spacing.xSmall) {
            if workspace.canChooseDatabase {
                // Without the list, there is still the current one.
                let options = database.map(catalog.databases.contains) == false ? [database].compactMap(\.self) + catalog.databases : catalog.databases
                menu("Database", symbol: "cylinder", current: database, options: options, name: workspace.connection.engine.databaseTitle, choose: workspace.useDatabase)
                    .disabled(workspace.isChangingDatabase || workspace.link.isWriting)
            }
            if let schema = catalog.schema { menu(workspace.connection.schemaNoun.singular, symbol: "square.stack.3d.up", current: schema, options: catalog.schemas, choose: catalog.selectSchema) }
        }
    }

    private func menu(_ title: String, symbol: String, current: String?, options: [String], name: @escaping (String) -> String = { $0 }, choose: @escaping (String) -> Void) -> some View {
        let label = current.map(name) ?? "Choose a \(title.lowercased())"
        return Menu {
            Picker(title, selection: Binding { current } set: { if let new = $0 { choose(new) } }) { ForEach(options, id: \.self) { Text(name($0)).tag(String?.some($0)) } }.pickerStyle(.inline)
        } label: {
            Label(label.count > 24 ? "\(label.prefix(12))…\(label.suffix(11))" : label, systemImage: symbol).labelStyle(.titleAndIcon)
        }
        .fixedSize()
        .help(current == nil ? label : "\(title): \(label)")
        .accessibilityLabel(title)
        .accessibilityValue(label)
    }
}

/// The state of the connection, and a way to open it again.
struct ConnectionStatusMenu: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        Menu {
            Section(host) {
                CommandMenuButton(.reconnect, workspace: workspace)
                if let edit = workspace.editConnection { Button("Edit connection…", systemImage: "slider.horizontal.3", action: edit) }
            }
        } label: {
            StatusPill(state.text, tone: state.tone, symbol: state.symbol)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(state.detail)
        .accessibilityLabel("Connection: \(state.text)")
    }

    private var host: String { workspace.connection.placeDetail }

    private var state: (text: String, tone: Tone, symbol: String?, detail: String) {
        // With the safe mode on, also who else stops the changes (D14).
        let guarantee = workspace.link.guarantee.map { "\n\($0.reason)" } ?? "", isFile = workspace.connection.isFile
        return switch workspace.link.status {
        case .connected(let server): (isFile ? "Open" : "Connected", .success, nil, "\(server.product) \(server.version) \(isFile ? "in" : "at") \(host)\(guarantee)")
        case .connecting: (isFile ? "Opening…" : "Connecting…", .neutral, "ellipsis", "\(isFile ? "Opening" : "Connecting to") \(host)")
        case .disconnected: (isFile ? "Not open" : "Not connected", .neutral, "bolt.horizontal", "It \(isFile ? "opens" : "connects") again when it is needed")
        case .failed(let failure): (isFile ? "Not open" : "Disconnected", .danger, nil, failure.message)
        }
    }
}

/// Refresh, or stop while the rows load.
struct ReloadButton: View {
    @Environment(WorkspaceModel.self) private var workspace
    var body: some View { CommandButton(workspace.selectedTab?.query == nil && workspace.canPerform(.stop) ? .stop : .refresh) }
}

/// Run, or stop what runs.
struct RunButton: View {
    @Environment(WorkspaceModel.self) private var workspace
    var body: some View { CommandButton(workspace.canPerform(.stop) ? .stop : .run) }
}

struct FilterButton: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        let count = if case .table(let table)? = workspace.selectedTab?.content { table.request.filter.partCount } else { 0 }
        Button { workspace.perform(.toggleFilters) } label: {
            Label(count == 0 ? "Filters" : "Filters (\(count))", systemImage: count == 0 ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .disabled(!workspace.canPerform(.toggleFilters))
        .help(WorkspaceCommand.toggleFilters.tooltip())
        .accessibilityValue(count == 0 ? "" : count == 1 ? "1 filter applied" : "\(count) filters applied")
    }
}

/// Save, with the number of changes that wait.
struct SaveButton: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        let count = workspace.selectedTab?.model.unsavedChangeCount ?? 0
        Button { workspace.perform(.saveChanges) } label: {
            if count == 0 {
                Label(workspace.title(of: .saveChanges), systemImage: WorkspaceCommand.saveChanges.symbol)
            } else {
                Label("Save \(count.formatted())", systemImage: WorkspaceCommand.saveChanges.symbol).labelStyle(.titleAndIcon)
            }
        }
        .disabled(!workspace.canPerform(.saveChanges))
        .help(WorkspaceCommand.saveChanges.tooltip(title: workspace.title(of: .saveChanges)))
        .accessibilityLabel(count == 1 ? "Save 1 change" : count == 0 ? workspace.title(of: .saveChanges) : "Save \(count.formatted()) changes")
    }
}
