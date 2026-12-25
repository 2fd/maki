import DBCore
import DBDesign
import DBLanguage
import DBStore
import Foundation
import Observation

/// One query tab: its text, and what came out of the last run (QRY-1…QRY-5).
///
/// Each tab has its own session. So a long query blocks neither the tables nor other queries, and what a statement leaves in the
/// session, such as a transaction or a temporary table, belongs to its tab.
@MainActor @Observable
final class QueryTabModel {
    enum Phase: Equatable {
        case idle
        /// Finding out what the statements do, before anything is sent.
        case checking
        case running, stopping
    }

    let number: Int
    let context: WorkspaceContext
    let link: SessionLink
    let language: QueryLanguage

    var text: String { didSet { if text != oldValue { textChanged() } } }
    /// UTF-16 offsets in `text`.
    var selection: Range<Int> { didSet { if selection != oldValue { context.host?.draftsChanged() } } }
    /// The saved query that it edits.
    var savedID: UUID?
    /// The entry of the history that it shows, until the text changes.
    private(set) var historyID: UUID?
    /// The history removed something from this text, so it cannot run as it is.
    private(set) var isCut: Bool

    private(set) var phase = Phase.idle
    /// While the service says what the statements read, which takes longer than the other checks.
    private(set) var isEstimating = false
    /// When the statement that is running started.
    private(set) var runningSince: Date?
    private(set) var results: [StatementResult] = []
    var selectedResultID: StatementResult.ID? { didSet { followsRun = false } }
    /// Where the last run failed.
    private(set) var marker: EditorMarker?
    /// Why the last attempt ran nothing at all.
    private(set) var refusal: Failure?
    /// A transaction that the user started and did not end.
    private(set) var hasOpenTransaction = false
    /// The connection was edited, but taking the new settings would end what this session is doing. It takes them when that ends.
    private(set) var waitsForSettings = false

    /// The sheets.
    private(set) var confirmation: RunConfirmation?
    var export: ExportModel?
    /// Something that failed and has no place of its own.
    var alert: Failure?
    /// Documents as JSON instead of a grid (DOC-1).
    var showsDocuments = false
    /// Part of the height for the editor.
    var editorShare = 0.45

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var moving: Task<Void, Never>?
    /// The results in front change as the run goes on, until the user chooses one.
    @ObservationIgnored private var followsRun = false
    /// The positions of the run still belong to the text.
    @ObservationIgnored private var isTextAsRun = false

    init(number: Int, draft: QueryDraft = QueryDraft(text: ""), historyID: UUID? = nil, context: WorkspaceContext) {
        self.number = number
        self.context = context
        self.historyID = historyID
        language = QueryLanguage(engine: context.connection.engine)
        link = SessionLink(config: context.connection, provider: context.services.provider, database: context.link.database)
        text = draft.text
        let length = draft.text.utf16.count, cursor = min(max(draft.cursor, 0), length)
        selection = cursor..<cursor + min(max(draft.selectionLength, 0), length - cursor)
        savedID = draft.savedID
        isCut = draft.isCut
    }

    var draft: QueryDraft { QueryDraft(text: text, cursor: selection.lowerBound, selectionLength: selection.count, savedID: savedID, isCut: isCut) }
    var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    private func textChanged() {
        (marker, isTextAsRun, isCut, historyID) = (nil, false, false, nil)
        context.host?.keep(self)
        context.host?.draftsChanged()
    }

    /// Adds a text at the cursor, as if the user had pasted it.
    func insert(_ new: String, isCut: Bool) {
        let units = text as NSString, range = selection.clamped(to: 0..<units.length)
        text = units.replacingCharacters(in: NSRange(range), with: new)
        selection = range.lowerBound + new.utf16.count..<range.lowerBound + new.utf16.count
        self.isCut = isCut
    }

    // MARK: Where it runs

    /// The database of its session, which `USE` can change.
    var database: String? { link.database ?? context.link.database }
    var isInAnotherDatabase: Bool { context.link.database.map { $0 != database } ?? false }
    /// The one in use. What the user can do was asked for the database of the window.
    var safeMode: SafeMode { isInAnotherDatabase ? context.connection.safeMode : context.safeMode }

    /// The window went to another database, and the queries go with it.
    func databaseChanged() {
        moving = Task { [link, context, previous = moving] in
            await previous?.value
            await link.follow(context.link.database)
        }
    }

    /// The user wants this tab back in the database of the window.
    func useDatabaseOfWindow() {
        guard isInAnotherDatabase, let name = context.link.database else { return }
        moving = Task { [self, previous = moving] in
            await previous?.value
            await link.follow(name)
            if link.database != name { alert = Failure("This tab could not go to “\(name)”", detail: "Finish what it is doing first, such as an open transaction.") }
        }
    }

    // MARK: Running

    var isRunning: Bool { phase == .running || phase == .stopping }
    var canRun: Bool { phase == .idle && !isCut && !isBlank }
    var selectedResult: StatementResult? { results.first { $0.id == selectedResultID } }

    /// The selection, or the statement under the cursor (QRY-2).
    func run(_ fragment: EditorFragment? = nil) {
        guard canRun, let fragment = fragment ?? EditorFragment.current(in: text, selection: selection, language: language) else { return }
        prepare(QueryStatement.split(text, in: fragment.range, language: language))
    }

    func runAll() { if canRun { prepare(QueryStatement.split(text, language: language)) } }

    private func prepare(_ statements: [QueryStatement]) {
        guard !statements.isEmpty else { return }
        refusal = nil
        phase = .checking
        isTextAsRun = true
        work = Task {
            await moving?.value
            // The one that the tab shows now, and that a question names. If the session is in another one by then, nothing runs.
            let database = database
            var run = await check(statements)
            guard !Task.isCancelled else { return phase = .idle }
            guard run.mode == safeMode else { return prepare(statements) }
            let cost = run.mistake == nil ? await cost(of: run, in: database) : nil
            if let cost { run = run.priced(cost) }
            guard !Task.isCancelled else { return phase = .idle }
            guard run.mode == safeMode else { return prepare(statements) }
            if let mistake = run.mistake {
                phase = .idle
                return refuse(run, because: mistake)
            }
            switch run.gate {
            case .allowed: await execute(run, in: database)
            case .refused(let reasons):
                phase = .idle
                refuse(run, because: reasons)
                refusal?.isOverLimit = cost?.overLimit.isEmpty == false
            case .needsConfirmation(let reasons):
                let question = await RunConfirmation.prepare(run, reasons: reasons, connection: context.connection, database: database)
                phase = .idle
                if !Task.isCancelled { confirmation = question }
            }
        }
    }

    private func check(_ statements: [QueryStatement]) async -> CheckedRun {
        await CheckedRun.check(statements, engine: context.connection.engine, mode: safeMode, canEndTransaction: waitsForSettings && hasOpenTransaction)
    }

    /// Before the question, so that there is only one.
    private func cost(of run: CheckedRun, in database: String?) async -> RunCost? {
        guard context.connection.serviceKind == .bigquery else { return nil }
        if case .refused = run.gate { return nil }
        isEstimating = true
        defer { isEstimating = false }
        return await link.cost(of: run.statements, limit: context.connection.maximumBytesPerQuery, in: database.map { .database($0) } ?? .any)
    }

    /// The text could never run, so there is nothing to allow or to confirm.
    private func refuse(_ run: CheckedRun, because mistake: CheckedRun.Mistake) {
        refusal = Failure(mistake.message, detail: run.statements.count > 1 ? "“\(mistake.statement.text.shortened(to: 80))”" : nil)
        let length = mistake.statement.text.utf16.count
        if isTextAsRun { marker = EditorMarker(offset: mistake.statement.offset + min(max(mistake.position ?? 0, 0), length), message: mistake.message) }
    }

    private func refuse(_ run: CheckedRun, because reasons: [String]) {
        // With several statements, say which ones.
        let texts = run.statements.count > 1 ? run.concerned.prefix(3).map { "“\($0.text.shortened(to: 80))”" } : []
        refusal = Failure(reasons.first ?? "", detail: (reasons.dropFirst() + texts).joined(separator: "\n"))
        if let first = run.concerned.first, isTextAsRun { marker = EditorMarker(offset: first.offset, message: reasons.last ?? "") }
    }

    /// The user read the statements and wants to run them.
    func confirm() {
        guard let confirmation, phase == .idle else { return }
        self.confirmation = nil
        // The rules changed while the question was open.
        guard confirmation.run.mode == safeMode else { return prepare(confirmation.run.statements) }
        if let rerun = confirmation.rerun {
            guard let result = results.first(where: { $0.id == rerun.result }) else { return }
            return runAgain(result, limit: rerun.limit)
        }
        phase = .checking
        work = Task { await execute(confirmation.run, in: confirmation.database) }
    }

    func cancelConfirmation() { confirmation = nil }

    private func execute(_ run: CheckedRun, in database: String?) async {
        context.host?.keep(self)
        let limit = context.services.settings.rowsPerPage
        results = zip(run.statements, run.kinds).map { StatementResult($0, title: $0.title(language: language), kind: $1, rowLimit: limit) }
        marker = nil
        selectedResultID = results.first?.id
        followsRun = true
        phase = .running
        await moving?.value
        var session = 0
        for (index, result) in results.enumerated() {
            // The rest counts on what the first part left in the session, such as a variable or a transaction. And after the user edits
            // the connection, the session may belong to another server, or the rules may be others.
            if index > 0 {
                guard await link.isOpen(sessionNumber: session), run.mode == safeMode else {
                    result.fail(Failure("The connection dropped or was edited, so the run ended here. This statement was not sent."))
                    break
                }
            }
            // The statements before it can change the database, as `USE` does.
            guard await perform(result, in: index == 0 ? database : link.database, limit: limit) else { break }
            session = link.sessionNumber
        }
        for result in results where result.outcome == .waiting { result.skip() }
        workEnded()
    }

    private func workEnded() {
        (phase, runningSince) = (.idle, nil)
        if waitsForSettings, !hasOpenTransaction { takeSettings() }
    }

    /// Runs one statement. Returns false if the ones after it must not run.
    private func perform(_ result: StatementResult, in database: String?, limit: Int) async -> Bool {
        if followsRun {
            selectedResultID = result.id
            followsRun = true
        }
        result.start()
        runningSince = .now
        // Without a name on screen, it runs where the connection starts.
        let scope = database.map { SessionLink.Scope.database($0) } ?? .any
        do { try await link.connect(in: scope) } catch {
            // It never reached the server, so it is not part of the history.
            end(result, with: error)
            return false
        }
        let start = ContinuousClock.now, text = result.statement.text
        do {
            let sets = try await link.write(in: scope) { try await $0.execute(text, options: ExecuteOptions(rowLimit: limit)) }
            show(sets, in: result, limit: limit)
            switch TransactionStep(text, language: language) {
            case .begins: hasOpenTransaction = true
            case .ends: hasOpenTransaction = false
            case nil: break
            }
            record(result, .succeeded, since: start)
            return !Task.isCancelled
        } catch {
            end(result, with: error)
            let failure = Failure(error)
            let status: HistoryStatus = isStop(error) ? .cancelled : failure.isOutcomeUnknown ? .outcomeUnknown : .failed
            record(result, status, since: start, error: status == .cancelled ? nil : error)
            return false
        }
    }

    /// A procedure can return several results. Each one gets its place, and the messages of the rest go with the last.
    private func show(_ sets: [ResultSet], in result: StatementResult, limit: Int) {
        var shown = sets.filter { !$0.columns.isEmpty }
        if shown.isEmpty { shown = [sets.last ?? ResultSet()] }
        if shown.count < sets.count { shown[shown.count - 1].notices = sets.flatMap(\.notices) }
        result.finish(with: shown[0], rowLimit: limit)
        guard shown.count > 1, let index = results.firstIndex(where: { $0 === result }) else { return }
        let more = shown.dropFirst().enumerated().map { position, set in
            // Without a kind: running it again would repeat everything that the procedure does.
            let extra = StatementResult(result.statement, title: "\(result.title) (\(position + 2))", kind: .unknown, rowLimit: limit)
            extra.finish(with: set, rowLimit: limit)
            return extra
        }
        results.insert(contentsOf: more, at: index + 1)
    }

    /// The user asked for it. The session may have closed because of that too.
    private func isStop(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError, DBError.cancelled: true
        case DBError.connection: Task.isCancelled
        default: false
        }
    }

    private func end(_ result: StatementResult, with error: any Error) {
        if case .connected = link.status {} else { sessionEnded() }
        if isStop(error) { return result.stop() }
        var line: Int?
        if let position = (error as? DBError)?.position, isTextAsRun {
            let offset = result.statement.offset + min(max(position, 0), result.statement.text.utf16.count)
            marker = EditorMarker(offset: offset, message: Failure(error).message)
            line = text.utf16.prefix(offset).reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        }
        result.fail(Failure(error), line: line)
    }

    private func record(_ result: StatementResult, _ status: HistoryStatus, since start: ContinuousClock.Instant, error: (any Error)? = nil) {
        // The same time that the result shows, if there is one.
        let duration = status == .succeeded ? result.set.duration : .now - start
        let rowCount = status != .succeeded ? nil : result.hasRows ? result.set.rows.count : result.set.affectedRows
        context.record(result.statement.text, status: status, database: link.database, duration: duration, rowCount: rowCount, error: error)
    }

    /// Runs the statement in front again, to read more rows.
    func loadMore() {
        guard phase == .idle, let result = selectedResult, let limit = result.nextLimit else { return }
        phase = .checking
        work = Task {
            var run = await check([result.statement])
            // It pays for the whole statement again.
            if let cost = await cost(of: run, in: database) { run = run.priced(cost) }
            guard !Task.isCancelled else { return phase = .idle }
            switch run.gate {
            case .allowed: runAgain(result, limit: limit)
            case .needsConfirmation(let reasons) where result.kind == .read:
                var question = await RunConfirmation.prepare(run, reasons: reasons, connection: context.connection, database: database)
                question.rerun = .init(result: result.id, limit: limit)
                phase = .idle
                if !Task.isCancelled { confirmation = question }
            case .needsConfirmation(let reasons), .refused(let reasons):
                phase = .idle
                refusal = Failure("The rules of this connection do not allow to run this statement again.", detail: reasons.joined(separator: "\n"))
            }
        }
    }

    private func runAgain(_ result: StatementResult, limit: Int) {
        phase = .running
        work = Task {
            await moving?.value
            _ = await perform(result, in: database, limit: limit)
            workEnded()
        }
    }

    /// The same statements once more, after something that may be over by now, such as a file that another app was using.
    func tryAgain() { if phase == .idle, !results.isEmpty { prepare(results.map(\.statement)) } }

    /// Asks the server to stop. The second time it does not wait for it: the session closes.
    func stop() {
        guard phase != .idle else { return }
        if phase == .stopping || link.status == .connecting { link.disconnect() }
        if phase == .running { phase = .stopping }
        work?.cancel()
    }

    /// A transaction ends with its session.
    private func sessionEnded() { hasOpenTransaction = false }

    // MARK: Editing the connection

    func connectionChanged() {
        // It was about the old connection.
        cancelConfirmation()
        waitsForSettings = interruption != nil && link.needsNewSession(for: context.connection)
        if !waitsForSettings { takeSettings() }
    }

    /// The user agreed to lose what the session is doing.
    func renewSession() {
        stop()
        takeSettings()
        link.disconnect()
        sessionEnded()
    }

    private func takeSettings() {
        waitsForSettings = false
        link.use(context.connection)
        if link.status == .disconnected { sessionEnded() }
    }

    /// Takes the user to the error.
    func revealError() { if let marker { selection = marker.offset..<marker.offset } }
    func dismissRefusal() { refusal = nil }
}

private extension DBError {
    /// UTF-16 offset in the statement.
    var position: Int? {
        switch self {
        case .server(let server): server.position
        case .syntax(_, let position): position
        default: nil
        }
    }
}
