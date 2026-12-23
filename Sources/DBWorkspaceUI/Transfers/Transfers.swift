import DBCore
import DBStore
import Foundation
import Observation
import Synchronization

/// The dumps and restores of one window, and the sheet that prepares the next one. They run on sessions of their own, so the tabs keep
/// working meanwhile.
@MainActor @Observable
final class Transfers {
    enum Sheet: Identifiable {
        case dump(DumpDraft)
        case restore(RestoreDraft)
        case result(Transfer)

        nonisolated var id: UUID {
            switch self {
            case .dump(let draft): draft.id
            case .restore(let draft): draft.id
            case .result(let transfer): transfer.id
            }
        }
    }

    private(set) var sheet: Sheet?
    /// The oldest first. The ones that ended stay until the user dismisses them.
    private(set) var all: [Transfer] = []
    /// The panel to choose a file is open.
    private(set) var isChoosingFile = false

    /// `nil` when the app does not offer dumps.
    let services: TransferServices?
    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private var isClosed = false
    /// The ones that were running when the window closed.
    @ObservationIgnored private var abandoned: [Transfer] = []

    init(context: WorkspaceContext) {
        self.context = context
        services = context.services.transfers
    }

    var running: [Transfer] { all.filter(\.isRunning) }
    /// The ones that run are the last, next to the end that is in sight, because they are the only ones that can be stopped.
    var inBar: [Transfer] { all.filter { !$0.isRunning } + running }

    /// `5 dumps and restores · 2 running`, when some of them have to be scrolled into sight.
    func overview(maximumVisible: Int) -> String? {
        guard all.count > maximumVisible else { return nil }
        let running = running.count
        return "\(all.count.formatted()) dumps and restores" + (running > 0 ? " · \(running.formatted()) running" : "")
    }

    /// Two at the same time would write over each other.
    var isRestoring: Bool { all.contains { $0.isRunning && $0.isRestore } }

    // MARK: Sheets

    func show(_ transfer: Transfer) {
        // The file that the user is about to choose needs the place.
        guard !isChoosingFile else { return }
        sheet = .result(transfer)
    }

    /// - Parameter objects: the ones chosen at first. Empty for the whole database.
    func prepareDump(of objects: [ObjectRef] = [], database: String) {
        guard let services, !isChoosingFile, sheet == nil else { return }
        let draft = DumpDraft(objects: objects, database: database, services: services, context: context, transfers: self)
        sheet = .dump(draft)
        draft.checkTools()
    }

    /// The window goes to another server or database, which is not the one that the sheet names.
    func closeDraft() { if case .result = sheet { return } else { closeSheet() } }

    /// - Parameter database: asked for after the user chose the file, because the window may have changed meanwhile.
    func prepareRestore(database: @escaping @MainActor () -> String?) {
        guard let services, !isChoosingFile, sheet == nil else { return }
        isChoosingFile = true
        Task {
            let url = await services.files.chooseFile(for: context.window())
            isChoosingFile = false
            guard let url, !isClosed, sheet == nil, let database = database() else { return }
            let draft = RestoreDraft(url: url, database: database, services: services, context: context, transfers: self)
            sheet = .restore(draft)
            draft.read()
        }
    }

    func closeSheet() {
        switch sheet {
        case .dump(let draft): draft.stop()
        case .restore(let draft): draft.stop()
        case .result, nil: break
        }
        sheet = nil
    }

    // MARK: Work

    func isWriting(to url: URL) -> Bool { all.contains { $0.isRunning && !$0.isRestore && $0.url.standardizedFileURL == url.standardizedFileURL } }

    func dump(_ request: DumpRequest, database: String, to url: URL) {
        guard let dumps = services?.dumps else { return }
        let file = DumpFile(url: url), connection = context.connection, config = connection.forDump(of: database)
        let transfer = Transfer(.dump(request), connection: connection, database: database, url: url, onAbandon: file.abandon)
        start(transfer) { progress in
            try await Self.write(request, of: config, to: file, with: dumps, progress)
        }
    }

    @concurrent
    private static func write(_ request: DumpRequest, of config: ConnectionConfig, to file: DumpFile, with dumps: any DumpProviding, _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let partial = try file.create()
        defer { partial.discard() }
        let report = try await dumps.dump(request, of: config, to: partial.file, progress: progress)
        // It may have ended before it heard that nobody wants it.
        try Task.checkCancellation()
        try partial.moveInPlace()
        return report
    }

    /// - Parameter copy: what the user saw, and nothing else.
    func restore(_ inspection: DumpInspection, from copy: any RestoreCopy, options: RestoreOptions, database: String, url: URL) {
        guard let dumps = services?.dumps else { return }
        let connection = context.connection, config = connection.forDump(of: database)
        let transfer = Transfer(.restore(inspection, options), connection: connection, database: database, url: url, size: copy.size)
        // Until its end, this may be the only trace of it if the app ends too.
        record(transfer, .running)
        start(transfer) { progress in
            // The inspection left the position somewhere else.
            _ = try copy.file.seek(offset: 0, from: .start)
            // The copy has to live until the end, because the descriptor is only valid with it.
            defer { withExtendedLifetime(copy) {} }
            return try await dumps.restore(copy.file, into: config, options: options, progress: progress)
        }
    }

    private func start(_ transfer: Transfer, _ work: @escaping Transfer.Work) {
        all.append(transfer)
        closeSheet()
        transfer.run(work) { [weak self, context] transfer in
            let status: HistoryStatus = switch transfer.phase {
            case .finished: .succeeded
            case .failed(let failure): failure.isOutcomeUnknown ? .outcomeUnknown : .failed
            case .stopped, .running, .stopping: .cancelled
            }
            Self.record(transfer, status, in: context)
            // Also after a failure: part of it may be there. A window that closed has nothing to refresh.
            guard transfer.isRestore, let self, all.contains(where: { $0 === transfer }) else { return }
            transfer.staleTabCount = context.host?.restored(into: transfer.database, of: transfer.connection) ?? 0
        }
    }

    private func record(_ transfer: Transfer, _ status: HistoryStatus) { Self.record(transfer, status, in: context) }

    private static func record(_ transfer: Transfer, _ status: HistoryStatus, in context: WorkspaceContext) {
        let report: DumpReport? = switch transfer.phase {
        case .finished(let report): report
        case .stopped(let report): report
        case .running, .stopping, .failed: nil
        }
        context.record(HistoryEntry(
            id: transfer.id, date: transfer.start, connectionID: transfer.connection.id, connectionName: transfer.connection.name, engine: transfer.connection.engine, database: transfer.database, origin: .user,
            kind: transfer.isRestore ? .restore : .dump, statement: transfer.historyText, status: status, duration: status == .running ? nil : transfer.duration / .seconds(1),
            rowCount: report?.items, errorMessage: transfer.historyMessage,
            file: HistoryFile(path: transfer.url.path(percentEncoded: false), bytes: status == .succeeded ? report?.bytes : nil)))
    }

    /// Takes a result off the screen.
    func dismiss(_ transfer: Transfer) { all.removeAll { $0 === transfer && !$0.isRunning } }

    /// The window is gone.
    func close() {
        isClosed = true
        closeSheet()
        abandoned = running
        for transfer in all { transfer.abandon() }
        all = []
    }

    /// After `close`, waits for the end of what it stopped.
    func finish() async { for transfer in abandoned { await transfer.end() } }
}

/// The file of a dump. The window can abandon it at any moment, also before it exists.
private final class DumpFile: Sendable {
    private let url: URL
    private let state = Mutex<(partial: PartialFile?, isAbandoned: Bool)>((nil, false))

    init(url: URL) { self.url = url }

    /// Only the user can read it: it has data of the database.
    func create() throws -> PartialFile {
        let partial = try PartialFile(for: url, permissions: .ownerReadWrite)
        let isAbandoned = state.withLock { state in
            state.partial = partial
            return state.isAbandoned
        }
        guard !isAbandoned else {
            partial.discard()
            throw CancellationError()
        }
        return partial
    }

    /// The app may end before the server stops, so the file does not wait for that.
    @Sendable func abandon() {
        let partial = state.withLock { state in
            state.isAbandoned = true
            return state.partial
        }
        partial?.discard()
    }
}

extension ConnectionConfig {
    /// `DumpProviding` always works with the database of the connection, and with the login that it has.
    func forDump(of name: String) -> ConnectionConfig {
        // The user asks for it, and not an agent.
        var config = forSession(.interactive(readOnly: false))
        guard hasDatabases else { return config }
        config.database = name
        // MongoDB looks for the user in the database of the connection, unless another option says where. With SRV, that option can also
        // come from DNS.
        if engine == .mongodb, name != database, !usesSRV, !options.keys.contains(where: { $0.lowercased() == "authsource" }) {
            config.options["authSource"] = database.flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
        }
        return config
    }
}
