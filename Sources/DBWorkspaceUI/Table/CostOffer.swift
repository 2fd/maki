import DBCore
import Foundation

/// The driver of BigQuery runs nothing the first time that somebody asks for rows that cost money: it throws what they cost. Asking for the same again
/// is how the user says yes (BQ-5).
struct CostOffer: Equatable, Sendable {
    /// What it reads and costs.
    let message: String

    init?(_ failure: Failure, on connection: ConnectionConfig) {
        guard connection.serviceKind == .bigquery, failure.message.hasSuffix(DBError.nothingRanYet) else { return nil }
        // That sentence is about how to ask the driver. Here there are buttons for it.
        message = failure.message.dropLast(DBError.nothingRanYet.count).trimmingCharacters(in: .whitespaces)
    }
}

/// Counts and rows that cost money, which only the user can ask for (D1-4, BQ-5, ATL-3).
extension TableTabModel {
    /// Nobody counted the rows, because it costs money. In BigQuery, the ones of a table without a filter are free, and the driver knows it.
    var offersCount: Bool { context.chargesForReading && page != nil && !isLoading && total == .unknown && !isCountedByPage }

    /// Its rows are the result of a query, so opening it is not enough to run it.
    var waitsForConsent: Bool {
        guard context.connection.serviceKind == .bigquery else { return false }
        return switch object.kind {
        case .view, .materializedView, .foreignTable: true
        case .table, .collection: false
        }
    }

    /// Why the rows did not load, when that is only what they cost.
    var rowsOffer: CostOffer? { failure.flatMap { CostOffer($0.reason, on: context.connection) } }
}

extension RowCount {
    /// No table has more, and the page numbers are calculated with it.
    var withinReason: RowCount { RowCount(value: min(max(value, 0), 1 << 52), isEstimate: isEstimate) }
}
