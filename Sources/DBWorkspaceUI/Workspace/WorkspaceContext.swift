import AppKit
import DBCore
import DBStore
import Foundation
import Observation

/// What a tab asks of its window.
@MainActor
protocol TabHost: AnyObject {
    /// There is work in the tab: another object must not take its place (WIN-4).
    func keep(_ tab: any TabModel)
    /// Something changed in a tab that may be in the background, such as an undone edit.
    func reveal(_ tab: any TabModel)
    /// The text of a query changed, and has to be stored soon.
    func draftsChanged()
    /// A change to a key was saved. The tabs and the list of keys have an old version of it.
    func keyChanged(_ mutation: KeyMutation)
    /// A restore ended, well or badly. Returns how many tables were not read again because of changes that are not saved.
    func restored(into database: String, of connection: ConnectionConfig) -> Int
    /// The server said what the user can do.
    func accessChanged()
    /// Its content is the one on screen.
    func isInFront(_ tab: any TabModel) -> Bool
}

/// What the tabs of one window share.
@MainActor @Observable
final class WorkspaceContext {
    fileprivate(set) var connection: ConnectionConfig
    let link: SessionLink
    /// Only counts rows. That can take minutes in a large table, and in the other session everything else would wait behind it.
    let counting: SessionLink
    let catalog: SchemaCatalog
    /// Only used with Redis and Memcached.
    let keys: KeyBrowserModel
    let queries: SavedQueryList
    let history: HistoryList
    @ObservationIgnored weak var host: (any TabHost)?
    /// A question that waits for an answer.
    var prompt: DiscardPrompt?
    /// The sheet that asks for the name of a query.
    var naming: QueryNaming?
    /// The sheet that asks before a change to a key.
    var keyChange: KeyChange?
    @ObservationIgnored let services: WorkspaceServices
    /// The one of the window, so that ⌘Z works everywhere in it.
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored var window: @MainActor () -> NSWindow? = { nil }
    /// Saves the value of an open cell editor. False when that value is not valid and the editor stays open.
    @ObservationIgnored var closeCellEditor: @MainActor () -> Bool = { true }
    @ObservationIgnored var isCellEditorOpen: @MainActor () -> Bool = { false }
    /// Something is written in an open cell editor, and nobody has it yet.
    var hasTextInCellEditor = false
    @ObservationIgnored private var recording: Task<Void, Never>?
    /// A count that takes longer is not worth the work of the server.
    @ObservationIgnored var countingLimit = Duration.seconds(60)

    init(connection: ConnectionConfig, services: WorkspaceServices) {
        self.connection = connection
        self.services = services
        link = SessionLink(config: connection, provider: services.provider)
        counting = SessionLink(config: connection, provider: services.provider)
        catalog = SchemaCatalog(link: link)
        keys = KeyBrowserModel(link: link)
        queries = SavedQueryList(store: services.savedQueries, connection: connection)
        history = HistoryList(store: services.history, connectionID: connection.id)
        catalog.usualSchema = { [weak self] in if case .bigQuery(let place)? = self?.connection.endpoint { place.dataset } else { nil } }
        link.onAccess = { [weak self] in
            self?.limitAgents()
            self?.host?.accessChanged()
        }
        // The keys are not in the catalog, and nobody keeps them.
        if let schemas = services.schemas, !connection.engine.isKeyValue {
            catalog.stored = { [weak self] in if let self { await schemas.snapshot(of: self.connection) } else { nil } }
            catalog.store = { [weak self] in if let self { await schemas.save($0, of: self.connection) } }
        }
    }

    // MARK: What the user can do

    /// The safe mode in use (QRY-5). A user that the server only lets read has nothing to confirm. The settings stay as they are, for the day
    /// when that user can write.
    var safeMode: SafeMode { link.access == .readOnly && connection.safeMode == .confirmWrites ? .off : connection.safeMode }

    /// Agents that log in as this user cannot write either. If the server let them later, it would be without anybody deciding it.
    private func limitAgents() {
        // Another database can have other permissions, and the agents start where the connection says.
        guard link.access == .readOnly, link.database == link.startingDatabase, connection.agentAccess == .readWrite, connection.agentCredentials == nil else { return }
        services.limitAgents?(connection)
    }

    /// Takes the edited settings that are safe with tables open: how the connection looks and what is allowed, and who logs in if it is
    /// still the same server. Returns false if `new` points to other data; then its credentials are not taken either, because the old
    /// server must not receive them.
    func takeSettings(of new: ConnectionConfig) -> Bool {
        let old = connection, isSamePlace = new.isSameTarget(as: old)
        var taken = new
        if !isSamePlace {
            taken.takeTarget(of: old)
            taken.takeLogin(of: old)
        }
        move(to: taken)
        limitAgents()
        return isSamePlace
    }

    /// Reads the lists of the sidebar again.
    func reload() {
        catalog.reload()
        if connection.engine.isKeyValue { keys.reload() }
    }

    /// For another database: forgets what the old one had.
    func reset() {
        catalog.reset()
        keys.reset()
    }

    func stopLoading() {
        catalog.stop()
        keys.stop()
    }

    /// Goes to another server or database. The open tables must be closed: their changes are not for it.
    func move(to new: ConnectionConfig) {
        connection = new
        link.use(new)
        counting.use(new)
    }

    // MARK: Counting

    /// Then nothing is read that the user did not ask for (D1-4, BQ-5, ATL-3).
    var chargesForReading: Bool { connection.serviceKind.chargesForReading || link.chargesForReading }
    /// Who charges: `Cloudflare D1`, `Atlas Data Federation`.
    var chargingService: String { link.chargesForReading ? link.server?.product ?? connection.serviceKind.displayName : connection.serviceKind.displayName }

    func count(_ object: ObjectRef, filter: RowFilter, in database: String?) async throws -> RowCount {
        await counting.follow(database)
        let work = Task { [counting] in try await counting.read(in: .database(database)) { try await $0.count(object, filter: filter) } }
        let limit = Task { [countingLimit] in
            try await Task.sleep(for: countingLimit)
            work.cancel()
        }
        defer { limit.cancel() }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    // MARK: Cell editor

    /// Waits while the user edits a cell of that tab. The editor only knows the position of its row, and after new rows arrive another
    /// row can be there.
    func cellEditorClosed(in tab: any TabModel) async {
        while !Task.isCancelled, isCellEditorOpen(), host?.isInFront(tab) == true { try? await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Work that would be lost

    /// Runs `proceed` once the work of those tabs may be lost: at once, or after the user agrees.
    func discardWork(of tabs: [any TabModel], because reason: DiscardPrompt.Reason, then proceed: @escaping @MainActor () -> Void) {
        // An open cell with a value that is not valid: its text goes with the tab.
        let typed = hasTextInCellEditor && reason.closesTables ? tabs.first { host?.isInFront($0) == true } : nil
        let count: @MainActor (any TabModel) -> Int = { $0.unsavedChangeCount + ($0 === typed ? 1 : 0) }
        let changed = services.settings.confirmsDiscardingChanges ? tabs.filter { count($0) > 0 } : []
        let interrupted = services.settings.confirmsStoppingQueries && reason.endsSessions ? tabs.filter { $0.interruption != nil } : []
        let discard: @MainActor () -> Void = {
            for tab in tabs where tab.unsavedChangeCount > 0 { tab.discardChanges() }
            proceed()
        }
        guard !changed.isEmpty || !interrupted.isEmpty else { return discard() }
        let work = DiscardPrompt.Work(changeCount: changed.reduce(0) { $0 + count($1) }, interruptions: interrupted.compactMap(\.interruption),
                                      subject: changed.count + interrupted.count == 1 ? (changed + interrupted).first?.title : nil)
        let save: (@MainActor () -> Void)? = if changed.count == 1, typed == nil, interrupted.isEmpty, let only = changed.first { { only.saveChanges(then: proceed) } } else { nil }
        prompt = DiscardPrompt(work: work, reason: reason, discard: discard, save: save)
    }

    /// Nothing in the window depends on it, so a failure to write the history is not shown.
    func record(_ statement: String, status: HistoryStatus, database: String?, duration: Duration, rowCount: Int? = nil, error: (any Error)? = nil) {
        let entry = HistoryEntry(connectionID: connection.id, connectionName: connection.name, engine: connection.engine, database: database, origin: .user,
                                 statement: statement, status: status, duration: duration / .seconds(1), rowCount: rowCount, errorMessage: error.map(historyMessage))
        record(entry)
    }

    /// Takes the place of an entry with the same identifier.
    func record(_ entry: HistoryEntry) {
        recording = Task { [store = services.history, history, recording] in
            // In order: the end of something must not be replaced by its start.
            await recording?.value
            // The stored entry has no secrets (CON-9), so it is the one to show.
            if let stored = try? await store.record(entry) { history.added(stored) }
        }
    }

    /// Returns when everything that was recorded until now is on the disk.
    func finishRecording() async { await recording?.value }

    /// The servers and the users must not stay on the disk (D7).
    private func historyMessage(_ error: any Error) -> String {
        (error as? DBError).map { ConnectionMask(connection).message(of: $0) } ?? Failure(error).message
    }
}

/// Asks before losing work.
struct DiscardPrompt: Identifiable {
    enum Reason: Equatable {
        case closeTab, reload, discard, changeDatabase, changeConnection
        /// The connection is the same one, but the session has to be another.
        case renewSession

        /// The others do not touch the sessions of the queries.
        fileprivate var endsSessions: Bool { self == .closeTab || self == .changeConnection || self == .renewSession }
        fileprivate var closesTables: Bool { self == .closeTab || self == .changeConnection || self == .changeDatabase }
    }

    struct Work: Equatable {
        /// Changes in rows that are not saved.
        var changeCount: Int
        /// Queries that run and transactions that are open.
        var interruptions: [TabInterruption]
        /// Name of the tab, when there is only one.
        var subject: String?
    }

    let id = UUID()
    let work: Work
    let reason: Reason
    let discard: @MainActor () -> Void
    /// Only when there is one tab to save.
    let save: (@MainActor () -> Void)?

    var title: String {
        guard work.changeCount > 0 else {
            return reason == .closeTab ? work.subject.map { "Close “\($0)”?" } ?? "Close the tabs?" : work.subject.map { "Disconnect “\($0)”?" } ?? "Disconnect the queries?"
        }
        let changes = work.changeCount == 1 ? "1 change" : "\(work.changeCount.formatted()) changes"
        return work.subject.map { "Save \(changes) to “\($0)”?" } ?? "Discard \(changes)?"
    }

    var message: String {
        let start: String? = switch reason {
        case .renewSession: "The new settings of the connection need another session. If you cancel, this work goes on in the old one until it ends."
        case .changeConnection where work.changeCount == 0: "The connection now points to another place."
        case _ where work.changeCount == 0: nil
        case .closeTab: "Closing the tab discards what is not saved."
        case .reload: "Loading again discards what is not saved."
        case .discard: "What you wrote cannot be brought back."
        case .changeDatabase: "Changing the database closes its tabs and discards what is not saved."
        case .changeConnection: "The connection now points to another place. Going there closes the open tabs and discards what is not saved."
        }
        return ([start].compactMap(\.self) + work.interruptions.sentences).joined(separator: "\n")
    }

    var discardTitle: String {
        guard work.changeCount == 0 else { return "Discard changes" }
        return "\(work.interruptions.contains(.query) ? "Stop" : "Roll back") and \(reason == .closeTab ? "close" : "reconnect")"
    }
}

extension [TabInterruption] {
    /// What closing does to each kind.
    var sentences: [String] {
        let queries = count { $0 == .query }, transactions = count { $0 == .transaction }
        return [
            queries == 0 ? nil : queries == 1 ? "A query is still running and will be stopped." : "\(queries.formatted()) queries are still running and will be stopped.",
            transactions == 0 ? nil : transactions == 1 ? "A transaction is open and will be rolled back." : "\(transactions.formatted()) transactions are open and will be rolled back.",
        ].compactMap(\.self)
    }
}
