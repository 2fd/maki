import DBCore
import DBStore
import Foundation
import Observation

/// The window of one connection (WIN-1): its session, what the sidebar shows and the open tabs.
///
/// The app creates one for each window and keeps it while the window exists, also while the app is locked (LOCK-7).
@MainActor @Observable
public final class WorkspaceModel: Identifiable {
    enum SidebarSection: Hashable, CaseIterable { case objects, queries, history }

    public nonisolated let id: ConnectionConfig.ID
    let context: WorkspaceContext
    /// Dumps and restores.
    let transfers: Transfers
    private(set) var tabs: [WorkspaceTab] = []
    private(set) var selectedTabID: WorkspaceTab.ID? { didSet { context.keys.selectedGroup = nil } }
    var sidebarSection = SidebarSection.objects
    var isInspectorVisible = true
    /// Something the user asked for the whole window, and failed.
    var failure: Failure?
    private(set) var isChangingDatabase = false
    /// Open Quickly, or the list of databases (WIN-5).
    var palette: PaletteModel?

    /// Queries whose tab was closed, to open them again. The last one is the newest.
    var closedQueries: [QueryDraft] = []
    @ObservationIgnored var storing: Task<Void, Never>?
    /// From the moment when the old ones were read until the window closes. At any other time, storing would delete them.
    @ObservationIgnored var keepsDrafts = false
    @ObservationIgnored private var isStarted = false

    public init(connection: ConnectionConfig, services: WorkspaceServices) {
        id = connection.id
        context = WorkspaceContext(connection: connection, services: services)
        transfers = Transfers(context: context)
        context.host = self
        context.keys.onExactMatch = { [weak self] in self?.open($0, isPreview: true) }
        link.onLostDatabase = { [weak self] name in
            self?.failure = Failure("The database “\(name)” cannot be used any more", detail: "It was deleted or renamed, or this user has no access to it now. The window went back to where the connection starts, and the open queries did not.")
        }
    }

    public var connection: ConnectionConfig { context.connection }
    var link: SessionLink { context.link }
    var catalog: SchemaCatalog { context.catalog }
    var selectedTab: WorkspaceTab? { tabs.first { $0.id == selectedTabID } }

    /// Changes that were not saved, in all the tabs, also the one that is being typed. Ask before closing the window or the app when it
    /// is not 0.
    public var unsavedChangeCount: Int { tabs.reduce(0) { $0 + $1.model.unsavedChangeCount } + (context.hasTextInCellEditor ? 1 : 0) }

    /// Queries, dumps and restores that are running. Closing the window or the app stops them.
    public var runningQueryCount: Int { tabs.count { $0.model.interruption == .query } + runningTransferCount }
    /// How many of `runningQueryCount` are dumps and restores.
    public var runningTransferCount: Int { transfers.running.count }
    /// The service of the restore that is running, if there is one: it decides what stays in the database when it stops (DMP-9).
    public var restoringService: ServiceKind? { transfers.running.first(where: \.isRestore)?.connection.serviceKind }

    struct ClosingQuestion: Equatable {
        let title: String, message: String, action: String
    }

    /// What to ask before the window closes, if there is something to lose.
    var closingQuestion: ClosingQuestion? {
        let settings = context.services.settings
        let changes = settings.confirmsDiscardingChanges ? unsavedChangeCount : 0
        let interruptions = settings.confirmsStoppingQueries ? tabs.compactMap(\.model.interruption).sentences + transfers.interruptions : []
        guard changes > 0 || !interruptions.isEmpty else { return nil }
        let title = changes == 0 ? "Close the window?" : changes == 1 ? "Close the window and discard 1 change?" : "Close the window and discard \(changes.formatted()) changes?"
        return ClosingQuestion(title: title, message: ((changes > 0 ? ["The changes in the open tabs are not saved."] : []) + interruptions).joined(separator: "\n"),
                               action: changes > 0 ? "Discard changes" : "Close window")
    }

    // MARK: Connection

    /// Brings back the queries that were open, connects and loads the list of objects. Does nothing if it already did.
    public func start() {
        if !isStarted {
            isStarted = true
            context.queries.load()
            restoreDrafts()
        }
        guard link.status == .disconnected, catalog.objects.value == nil, !catalog.objects.isLoading else { return }
        context.reload()
    }

    /// The connection was edited. If it points to another server or database, the open tables are closed, after asking if there are
    /// changes; if the user says no, the window stays where it was.
    public func update(_ connection: ConnectionConfig) {
        guard connection != context.connection else { return }
        // The text of an open cell is work too. If it is not valid, the question counts it.
        _ = finishEditing()
        // They already have an answer.
        let waiting = Set(tabs.filter { $0.query?.waitsForSettings == true }.map(\.id))
        let isSamePlace = context.takeSettings(of: connection)
        if !isSamePlace { transfers.closeDraft() }
        for tab in tabs { tab.model.connectionChanged() }
        guard isSamePlace else {
            return context.discardWork(of: tabs.map(\.model), because: .changeConnection) { [self] in
                closeTabsOfDatabase()
                context.reset()
                context.move(to: connection)
                for tab in tabs { tab.query?.renewSession() }
                context.reload()
            }
        }
        if link.status == .disconnected { context.reload() }
        let busy = tabs.filter { !waiting.contains($0.id) }.compactMap(\.query).filter(\.waitsForSettings)
        context.discardWork(of: busy, because: .renewSession) { for query in busy { query.renewSession() } }
    }

    /// Opens the settings of the connection. `nil` if the app does not have a place for them.
    var editConnection: (() -> Void)? {
        context.services.editConnection.map { edit in { [id] in edit(id) } }
    }

    func reconnect() {
        link.disconnect()
        context.counting.disconnect()
        context.reload()
        if let model = selectedTab?.model, model.canPerform(.refresh), model.unsavedChangeCount == 0 { model.perform(.refresh) }
    }

    func stopConnecting() {
        link.disconnect()
        context.stopLoading()
    }

    /// The window closed: ends the sessions and the work of every tab. Changes in rows that were not saved are lost; the text of the
    /// queries is stored for the next time.
    public func close() {
        transfers.close()
        storeDraftsNow()
        for tab in tabs { tab.model.close() }
        tabs = []
        selectedTabID = nil
        context.stopLoading()
        link.close()
        context.counting.close()
    }

    /// Closes the tables of the current database, after asking if there are changes.
    func useDatabase(_ name: String) {
        guard !isChangingDatabase, !link.isWriting, finishEditing() else { return }
        guard name != link.database else {
            for tab in tabs { tab.query?.useDatabaseOfWindow() }
            return
        }
        context.discardWork(of: tabs.filter(\.model.belongsToDatabase).map(\.model), because: .changeDatabase) { [self] in
            closeTabsOfDatabase()
            context.reset()
            isChangingDatabase = true
            Task {
                do {
                    try await link.useDatabase(name)
                    for tab in tabs { tab.query?.databaseChanged() }
                } catch { failure = Failure("The database could not be changed", because: error) }
                isChangingDatabase = false
                context.reload()
            }
        }
    }

    private func closeTabsOfDatabase() { removeTabs(Set(tabs.filter(\.model.belongsToDatabase).map(\.id))) }

    // MARK: Tabs

    /// Shows an object. If it is already open, goes to its tab.
    /// - Parameter isPreview: one click: the tab gives its place to the next object, unless there is work in it (WIN-4).
    public func open(_ object: ObjectRef, isPreview: Bool = false) {
        if let tab = tabs.first(where: { $0.shows(object) }) {
            if !isPreview { tab.pin() }
            return selectTab(tab.id)
        }
        insert(isPreview: isPreview) { .table(TableTabModel(object: object, context: context)) }
    }

    /// Puts a new tab in the place of the preview, or after the selected one.
    func insert(isPreview: Bool, _ content: () -> WorkspaceTab.Content) {
        guard finishEditing() else { return }
        let tab = WorkspaceTab(content(), isPreview: isPreview)
        if isPreview, let index = tabs.firstIndex(where: \.isPreview) {
            tabs[index].model.close()
            tabs[index] = tab
        } else {
            tabs.insert(tab, at: tabs.firstIndex { $0.id == selectedTabID }.map { $0 + 1 } ?? tabs.endIndex)
        }
        selectedTabID = tab.id
        tab.model.activate()
    }

    func selectTab(_ id: WorkspaceTab.ID?) {
        guard id != selectedTabID, id == nil || tabs.contains(where: { $0.id == id }), finishEditing() else { return }
        selectedTabID = id
        selectedTab?.model.activate()
        draftsChanged()
    }

    func closeTabs(_ ids: Set<WorkspaceTab.ID>) {
        guard finishEditing() else { return }
        let closing = tabs.filter { ids.contains($0.id) }
        // The question names the tab, so show it.
        if let busy = closing.first(where: { $0.model.unsavedChangeCount > 0 }) ?? closing.first(where: { $0.model.interruption != nil }) { selectTab(busy.id) }
        context.discardWork(of: closing.map(\.model), because: .closeTab) { [self] in removeTabs(ids) }
    }

    /// Closes tabs without asking, and shows the nearest one if the one in front was among them.
    func removeTabs(_ ids: Set<WorkspaceTab.ID>) {
        let closing = tabs.filter { ids.contains($0.id) }
        guard !closing.isEmpty else { return }
        remember(closing)
        for tab in closing { tab.model.close() }
        let position = tabs.firstIndex { $0.id == selectedTabID } ?? 0
        let next = tabs[position...].first { !ids.contains($0.id) } ?? tabs[..<position].last { !ids.contains($0.id) }
        tabs.removeAll { ids.contains($0.id) }
        if selectedTab == nil { selectTab(next?.id) }
        draftsChanged()
    }

    private func finishEditing() -> Bool {
        guard let model = selectedTab?.model else { return true }
        return context.closeCellEditor() && model.finishEditing()
    }

    // MARK: Commands

    public func canPerform(_ command: WorkspaceCommand) -> Bool {
        guard context.prompt == nil, context.naming == nil, context.keyChange == nil, transfers.sheet == nil, !transfers.isChoosingFile, selectedTab?.model.isShowingSheet != true else { return false }
        return switch command {
        case .closeTab: selectedTab != nil
        case .previousTab, .nextTab: tabs.count > 1
        case .selectTab(let index): tabs.indices.contains(index)
        case .toggleInspector: true
        case .reconnect: link.status != .connecting && !link.isWriting
        case .refresh: selectedTab?.model.canPerform(.refresh) ?? true
        case .newQuery, .openQuickly: true
        case .showStatistics: connection.engine == .memcached
        case .switchDatabase: canChooseDatabase && !isChangingDatabase && !link.isWriting
        case .reopenQuery: !closedQueries.isEmpty
        case .dump: transfers.services != nil
        case .restore: transfers.services != nil && !transfers.isRestoring
        default: selectedTab?.model.canPerform(command) ?? false
        }
    }

    /// Also when none is in use, as after connecting to MySQL without a name.
    var canChooseDatabase: Bool { connection.hasDatabases && (link.database != nil || !catalog.databases.isEmpty) }
    /// The server has databases and this window is in none of them.
    var hasNoDatabase: Bool { connection.hasDatabases && link.database == nil && !catalog.databases.isEmpty }

    /// What it does to the tab in front.
    func title(of command: WorkspaceCommand) -> String { selectedTab?.model.title(of: command) ?? command.title }

    public func perform(_ command: WorkspaceCommand) {
        guard canPerform(command), !command.needsClosedEditor || finishEditing() else { return }
        let openPalette = palette
        palette = nil
        switch command {
        // The same keys close it.
        case .openQuickly: if openPalette?.mode != .everything { palette = PaletteModel(.everything, workspace: self) }
        case .switchDatabase: if openPalette?.mode != .databases { palette = PaletteModel(.databases, workspace: self) }
        case .newQuery: newQuery()
        case .reopenQuery: reopenQuery()
        case .closeTab: if let selectedTabID { closeTabs([selectedTabID]) }
        case .previousTab: moveSelection(by: -1)
        case .nextTab: moveSelection(by: 1)
        case .selectTab(let index): selectTab(tabs[index].id)
        case .toggleInspector: isInspectorVisible.toggle()
        case .reconnect: reconnect()
        case .showStatistics: showStatistics()
        case .dump: askForDump()
        case .restore: askForRestore()
        case .refresh:
            selectedTab?.model.perform(.refresh)
            // To read one key again must not cost another walk through all of them. The list has its own button.
            if selectedTab?.isAboutKeys != true { context.reload() }
        default: selectedTab?.model.perform(command)
        }
    }

    private func moveSelection(by step: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(index + step + tabs.count) % tabs.count].id)
    }
}

extension WorkspaceModel: TabHost {
    func keep(_ tab: any TabModel) { tabs.first { $0.model === tab }?.pin() }
    func reveal(_ tab: any TabModel) { selectTab(tabs.first { $0.model === tab }?.id ?? selectedTabID) }
    func isInFront(_ tab: any TabModel) -> Bool { selectedTab?.model === tab }
    func accessChanged() { for tab in tabs { if case .table(let table) = tab.content { table.connectionChanged() } } }

    func draftsChanged() {
        // While the user types, once in a while is enough.
        guard keepsDrafts, storing == nil else { return }
        storing = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            storing = nil
            await storeDrafts()
        }
    }
}

extension WorkspaceTab {
    func shows(_ object: ObjectRef) -> Bool {
        switch content {
        case .table(let model): model.object == object
        case .query, .key, .statistics: false
        }
    }
}
