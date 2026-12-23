import DBCore
import DBDesign
import DBLanguage
import Foundation

/// The question before statements that the rules of the connection do not let run at once (QRY-5).
struct RunConfirmation: Identifiable, Sendable {
    let id = UUID()
    let run: CheckedRun
    /// Only the statements that the question is about.
    let text: StatementText
    let reasons: [String]
    let connection: ConnectionConfig
    let database: String?
    /// For a statement that already ran, and would run again to show more rows.
    var rerun: Rerun?

    struct Rerun: Sendable {
        let result: StatementResult.ID
        let limit: Int
    }

    /// A long script takes a while to lay out and colour, so not on the main thread.
    @concurrent
    static func prepare(_ run: CheckedRun, reasons: [String], connection: ConnectionConfig, database: String?) async -> RunConfirmation {
        let language = QueryLanguage(engine: connection.engine)
        let text = run.concerned.map(\.text).joined(separator: language.sqlDialect == nil ? "\n" : ";\n\n")
        return RunConfirmation(run: run, text: StatementText(text, language: language), reasons: reasons, connection: connection, database: database)
    }

    var title: String { rerun != nil ? "Run it again?" : run.statements.count == 1 ? "Run this statement?" : "Run \(run.statements.count.formatted()) statements?" }

    /// Says that the text is not the whole run.
    var selectionNote: String? {
        guard run.concerned.count < run.statements.count else { return nil }
        return run.concerned.count == 1 ? "One of them needs your confirmation:" : "\(run.concerned.count.formatted()) of them need your confirmation:"
    }
}
