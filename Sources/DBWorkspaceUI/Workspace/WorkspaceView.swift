import AppKit
import DBCore
import DBDesign
import SwiftUI

/// The window of one connection: sidebar, tabs, inspector and status bar.
///
/// The app owns the model, creates one window for each connection, adds `WorkspaceMenus` to its commands and calls
/// `WorkspaceModel.close()` when the window closes.
public struct WorkspaceView: View {
    @Bindable private var workspace: WorkspaceModel
    @Environment(\.undoManager) private var undoManager
    @State private var addressWidth = ConnectionHeading.addressWidth(inWindowOf: 0)

    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    public var body: some View {
        NavigationSplitView {
            // Keys have more columns than tables, and longer names.
            SidebarView().navigationSplitViewColumnWidth(min: 200, ideal: workspace.connection.engine.isKeyValue ? 320 : 240, max: 480)
        } detail: {
            WorkspaceDetail().frame(minWidth: 420, minHeight: 280)
        }
        .inspector(isPresented: $workspace.isInspectorVisible) { InspectorPane().inspectorColumnWidth(min: 220, ideal: 280, max: 520) }
        .toolbar { WorkspaceToolbar(workspace: workspace, addressWidth: addressWidth) }
        // The heading of the toolbar says it. The title stays for the Window menu and Mission Control.
        .toolbar(removing: .title)
        .onGeometryChange(for: CGFloat.self) { ConnectionHeading.addressWidth(inWindowOf: $0.size.width) } action: { addressWidth = $0 }
        .toolbarBackground(EnvironmentStyle(workspace.connection.environment).color.tint, for: .windowToolbar)
        .toolbarBackgroundVisibility(workspace.connection.environment == .local ? .automatic : .visible, for: .windowToolbar)
        .navigationTitle(workspace.connection.name)
        .navigationSubtitle(workspace.connection.windowSubtitle)
        .questions(of: workspace)
        .overlay { PaletteLayer() }
        .focusedSceneValue(\.workspace, workspace)
        .background { WindowReader(context: workspace.context) }
        .environment(workspace)
        .environment(\.valueFormat, workspace.context.services.settings.valueFormat)
        .onChange(of: undoManager, initial: true) { workspace.context.undoManager = undoManager }
        .task { workspace.start() }
    }
}

/// The middle of the window.
struct WorkspaceDetail: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        VStack(spacing: 0) {
            if !workspace.tabs.isEmpty { TabBar() }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            TransferBar()
            StatusBar()
        }
        .background(Palette.surface)
    }

    @ViewBuilder private var content: some View {
        if let tab = workspace.selectedTab {
            TabContentView(tab: tab).id(tab.id)
        } else {
            let name = workspace.connection.name, isFile = workspace.connection.isFile
            switch workspace.link.status {
            // The catalog looks for what it knew before it connects.
            case .connecting,
                 .disconnected where workspace.catalog.objects.isLoading:
                Delayed { LoadingState("\(isFile ? "Opening" : "Connecting to") \(name)…", cancel: workspace.stopConnecting) }
            case .failed(let failure): ConnectionFailure(failure: failure)
            case .disconnected:
                EmptyState(isFile ? "The file is not open" : "Not connected", symbol: "bolt.horizontal", actionTitle: isFile ? "Open" : "Connect", action: workspace.reconnect)
            case .connected:
                let engine = workspace.connection.engine
                // Open Quickly does not know the keys: there can be millions.
                let hint = engine.isKeyValue ? "Select a key in the sidebar." : "Select a \(engine.objectNoun.singular.lowercased()) in the sidebar, or press \(WorkspaceCommand.openQuickly.keys) to find one."
                let command = engine == .memcached ? WorkspaceCommand.showStatistics : .newQuery
                EmptyState("No tab open", message: hint, symbol: "sidebar.leading", actionTitle: command.title) { workspace.perform(command) }
            }
        }
    }
}

/// Why there is no connection, and the two ways out: the same again, or other settings.
private struct ConnectionFailure: View {
    @Environment(WorkspaceModel.self) private var workspace
    let failure: Failure

    var body: some View {
        VStack(spacing: Spacing.medium) {
            // The name of the connection is in the title of the window, and the message says the server.
            ErrorState(failure.isBusy ? workspace.connection.busyTitle : workspace.connection.isFile ? "Could not open the file" : "Could not connect", message: failure.message, detail: failure.detail).fixedSize(horizontal: false, vertical: true).padding(.bottom, -Spacing.xLarge)
            HStack(spacing: Spacing.small) {
                if let edit = workspace.editConnection {
                    let button = Button("Edit connection…", action: edit)
                    // The same password does not work the second time.
                    if failure.isAboutLogin { button.buttonStyle(.borderedProminent) } else { button }
                }
                Button("Try again", action: workspace.reconnect)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The view of each kind of tab.
struct TabContentView: View {
    let tab: WorkspaceTab

    var body: some View {
        switch tab.content {
        case .table(let table): TableTabView(table: table)
        case .query(let query): QueryTabView(query: query)
        case .key(let key): KeyTabView(key: key)
        case .statistics(let statistics): StatisticsTabView(statistics: statistics)
        }
    }
}

/// What the inspector shows for each kind of tab.
struct InspectorPane: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        switch workspace.selectedTab?.content {
        case .table(let table) where table.face == .structure: NothingToInspect(message: "Show the \(table.rowNoun.plural) and select one.")
        case .table(let table):
            RowInspector(row: table.inspectedRow, selectedCount: table.selection.rows.count, focusedField: table.focusedCell?.column, noun: table.rowNoun.singular.sentenceCased, drafts: table.drafts,
                         clipboard: workspace.context.services.clipboard, actions: table.canEditCells ? actions(for: table) : nil)
        case .query(let query):
            if let result = query.selectedResult, result.hasRows {
                RowInspector(row: result.inspectedRow, selectedCount: result.selection.rows.count, focusedField: result.selection.cell?.column, drafts: result.drafts, clipboard: workspace.context.services.clipboard)
            } else {
                NothingToInspect(message: "Run a query and select a row.")
            }
        case .key(let key): KeyInspector(key: key, clipboard: workspace.context.services.clipboard)
        case .statistics: NothingToInspect()
        case nil:
            NothingToInspect(message: workspace.connection.engine.isKeyValue ? "Open a key." : "Open a \(workspace.connection.engine.objectNoun.singular.lowercased()) and select a row.")
        }
    }

    private func actions(for table: TableTabModel) -> RowInspector.Actions {
        func cell(_ field: Int) -> GridCell? { table.selection.rows.first.map { GridCell(row: $0, column: field) } }
        return RowInspector.Actions(
            commit: { field in
                guard let cell = cell(field) else { return }
                table.drafts.commit(field) { try table.commit(.text($1), to: cell) }
            },
            set: { input, field in
                guard let cell = cell(field) else { return }
                do { try table.commit(input, to: cell) } catch { table.alert = Failure(error) }
            },
            revert: { field in if let cell = cell(field) { table.revert(cell) } })
    }
}

struct NothingToInspect: View {
    var message: String?
    var body: some View { EmptyState("Nothing to inspect", message: message, symbol: "sidebar.trailing").background(Palette.surface) }
}

private extension View {
    /// The dialogs of the window.
    func questions(of workspace: WorkspaceModel) -> some View {
        let context = workspace.context
        return confirmationDialog(context.prompt?.title ?? "", isPresented: Binding { context.prompt != nil } set: { if !$0 { context.prompt = nil } }, presenting: context.prompt) {
            DiscardPromptButtons(prompt: $0)
        } message: {
            Text($0.message)
        }
        .failureAlert(Binding { workspace.failure } set: { workspace.failure = $0 })
        .sheet(item: Binding { context.naming } set: { if $0 == nil { context.naming = nil } }) { QueryNamingView(naming: $0) }
        .sheet(item: Binding { context.keyChange } set: { if $0 == nil { context.keyChange?.cancel() } }) { KeyChangeView(change: $0) }
        .sheet(item: Binding { workspace.transfers.sheet } set: { if $0 == nil { workspace.transfers.closeSheet() } }) { TransferSheet(sheet: $0, workspace: workspace) }
        .dismissalConfirmationDialog(workspace.closingQuestion?.title ?? "", shouldPresent: workspace.closingQuestion != nil) {
            Button(workspace.closingQuestion?.action ?? "", role: .destructive) {}
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(workspace.closingQuestion?.message ?? "")
        }
    }
}

/// Open Quickly over the rest of the window. A click outside closes it.
struct PaletteLayer: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        if let palette = workspace.palette {
            ZStack(alignment: .top) {
                Color.clear.contentShape(.rect).onTapGesture(perform: palette.close).accessibilityHidden(true)
                PaletteView(palette: palette).padding(.top, 72).padding(.horizontal, Spacing.large)
            }
            .id(palette.mode)
        }
    }
}

