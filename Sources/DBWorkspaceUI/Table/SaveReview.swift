import DBCore
import DBDesign
import DBLanguage
import DBStore
import Foundation
import Observation

/// The statements that will run, for the user to read before they do (DAT-4), and the result of running them.
///
/// Only this type applies changes, and only the ones whose statements it shows.
@MainActor @Observable
final class SaveReview: Identifiable {
    enum Phase: Equatable {
        case reviewing, saving
        case failed(Failure)
    }

    let changes: ChangeSet
    let summary: StagedRows.Summary
    let text: StatementText
    /// What the safe mode asks for (QRY-5). It may have become read-only since the sheet opened.
    var gate: SafeModeGate { context.connection.safeMode == .readOnly ? .refused(["This connection is read-only."]) : preparedGate }
    let connection: ConnectionConfig
    let database: String?
    private(set) var phase = Phase.reviewing

    @ObservationIgnored private let preparedGate: SafeModeGate
    @ObservationIgnored private let statement: String
    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    @ObservationIgnored private var saving: Task<Void, Never>?

    var isSaving: Bool { phase == .saving }
    /// After a failure that nobody knows the result of, running the same again could repeat it.
    var canSave: Bool {
        if case .refused = gate { return false }
        return switch phase {
        case .reviewing: true
        case .saving: false
        case .failed(let failure): !failure.isOutcomeUnknown
        }
    }

    static func prepare(changes: ChangeSet, summary: StagedRows.Summary, statements: [String], database: String?, context: WorkspaceContext,
                        onSaved: @escaping @MainActor () -> Void) async -> SaveReview {
        let statement = statements.map { "\($0);" }.joined(separator: "\n")
        let connection = context.connection
        let (text, gate) = await examine(statement, statements, connection)
        return SaveReview(changes: changes, summary: summary, statement: statement, text: text, gate: gate, connection: connection, database: database, context: context,
                          onSaved: onSaved)
    }

    private init(changes: ChangeSet, summary: StagedRows.Summary, statement: String, text: StatementText, gate: SafeModeGate, connection: ConnectionConfig,
                 database: String?, context: WorkspaceContext, onSaved: @escaping @MainActor () -> Void) {
        self.changes = changes
        self.summary = summary
        self.statement = statement
        self.text = text
        preparedGate = gate
        self.connection = connection
        self.database = database
        self.context = context
        self.onSaved = onSaved
    }

    /// Thousands of changes take a while, so not on the main thread.
    @concurrent
    private static func examine(_ statement: String, _ statements: [String], _ connection: ConnectionConfig) async -> (StatementText, SafeModeGate) {
        var reasons: [String] = [], refusals: [String] = []
        for statement in statements {
            switch SafeModeGate.decision(for: statement, engine: connection.engine, mode: connection.safeMode) {
            case .allowed: break
            case .needsConfirmation(let new): reasons += new.filter { !reasons.contains($0) }
            case .refused(let new): refusals += new.filter { !refusals.contains($0) }
            }
        }
        let gate: SafeModeGate = refusals.isEmpty ? reasons.isEmpty ? .allowed : .needsConfirmation(reasons) : .refused(refusals)
        return (StatementText(statement, language: QueryLanguage(engine: connection.engine)), gate)
    }

    func save() {
        guard canSave else { return }
        phase = .saving
        saving = Task {
            let start = ContinuousClock.now
            do {
                try await context.link.write(in: .database(database)) { [changes] in try await $0.apply(changes) }
                record(.succeeded, since: start)
                onSaved()
            } catch DBError.cancelled {
                phase = .reviewing
                record(.cancelled, since: start)
            } catch {
                let failure = Failure(error)
                phase = .failed(failure)
                record(failure.isOutcomeUnknown ? .outcomeUnknown : .failed, since: start, error: error)
            }
        }
    }

    /// Asks the server to stop. What it already did is rolled back.
    func stop() { saving?.cancel() }

    private func record(_ status: HistoryStatus, since start: ContinuousClock.Instant, error: (any Error)? = nil) {
        context.record(statement, status: status, database: database, duration: .now - start, rowCount: status == .succeeded ? summary.total : nil, error: error)
    }
}
