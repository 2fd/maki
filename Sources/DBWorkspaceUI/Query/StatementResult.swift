import DBCore
import DBDesign
import Foundation
import Observation

/// One statement of a run and what came out of it: a tab in the results (QRY-3).
@MainActor @Observable
final class StatementResult: Identifiable {
    enum Outcome: Equatable {
        case waiting
        case running
        case finished
        case failed(Failure)
        /// The user cancelled it.
        case stopped
        /// Something before it failed or was cancelled.
        case skipped
    }

    nonisolated let id = UUID()
    let statement: QueryStatement
    let title: String
    let kind: StatementKind
    private(set) var outcome = Outcome.waiting
    private(set) var set = ResultSet()
    private(set) var content = GridContent(loadID: 0, columns: [], rows: [])
    /// The limit that the rows on screen were read with.
    private(set) var rowLimit: Int
    /// It runs again with a higher limit. The rows on screen stay.
    private(set) var isReloading = false
    /// Why that did not work.
    var reloadFailure: Failure?
    /// Line of the error in the text that ran, from 1.
    private(set) var failedLine: Int?

    var selection = GridSelection()
    var layout = GridLayout()
    let drafts = FieldDrafts()

    init(_ statement: QueryStatement, title: String, kind: StatementKind, rowLimit: Int) {
        self.statement = statement
        self.title = title
        self.kind = kind
        self.rowLimit = rowLimit
    }

    var hasRows: Bool { !set.columns.isEmpty }
    var isRunning: Bool { outcome == .running || isReloading }

    func start() { if outcome == .finished { (isReloading, reloadFailure) = (true, nil) } else { outcome = .running } }

    func finish(with set: ResultSet, rowLimit: Int) {
        self.set = set
        self.rowLimit = rowLimit
        // Not a new load: with more rows, the user goes on from the same place.
        content = GridContent(loadID: 0, columns: set.columns.map(GridColumn.init), rows: set.rows)
        if let last = selection.rows.last, last >= set.rows.count { selection = GridSelection() }
        (outcome, isReloading) = (.finished, false)
    }

    func fail(_ failure: Failure, line: Int? = nil) {
        if isReloading { (isReloading, reloadFailure) = (false, failure) } else { (outcome, failedLine) = (.failed(failure), line) }
    }

    func stop() { if isReloading { isReloading = false } else { outcome = .stopped } }
    func skip() { outcome = .skipped }

    // MARK: More rows

    /// The grid is made for this many (DAT-1).
    static let maximumRows = 100_000

    /// The limit for running it again to see more rows. `nil` if that is no use, or if repeating the statement repeats its effect.
    var nextLimit: Int? {
        guard outcome == .finished, set.isTruncated, kind == .read, rowLimit < Self.maximumRows else { return nil }
        return min(rowLimit * 10, Self.maximumRows)
    }

    // MARK: Selection

    /// The selected rows, for copying.
    var selectedSet: ResultSet {
        let rows = selection.rows.filter(set.rows.indices.contains)
        return ResultSet(columns: set.columns, rows: rows.map { set.rows[$0] }, documents: set.documents.map { all in rows.compactMap { all.indices.contains($0) ? all[$0] : nil } })
    }

    /// `nil` unless exactly one row is selected.
    var inspectedRow: InspectedRow? {
        guard selection.rows.count == 1, let index = selection.rows.first, set.rows.indices.contains(index) else { return nil }
        return InspectedRow(number: index + 1, values: set.rows[index], columns: set.columns)
    }
}
