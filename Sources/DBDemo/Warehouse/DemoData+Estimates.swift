import DBCore
import Foundation

/// What the request of an agent shows before it is approved (BQ-2).
extension DemoData {
    /// Of a query in the United States, whose price is known.
    public static let estimateWithCost = QueryEstimate(scan: .atMost(12 << 30), cost: QueryEstimate.Cost(amount: Decimal(12) * 6.25 / 1024), billingProject: "example-billing", region: "US",
                                                       kind: .read, statementType: "SELECT")
    /// Of the same one in another region.
    public static let estimateWithoutCost = QueryEstimate(scan: .atMost(12 << 30), billingProject: "example-project", region: "EU", kind: .read, statementType: "SELECT", warnings: [
        StatementWarning(severity: .info, message: "This app does not know the price of EU. In the United States it would be about $0.07."),
    ])
}
