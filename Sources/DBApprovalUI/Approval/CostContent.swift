import DBAgent
import DBCore
import Foundation

/// What a statement reads and costs, where the service charges for it (BQ-2). Everything that nobody could tell is said as unknown.
struct CostContent: Sendable, Hashable {
    /// `Up to 12 GiB`
    let amount: String
    /// `About $0.07`
    let price: String
    /// Then nothing on screen tells the user what it can cost.
    let isPriceUnknown: Bool
    /// The project that pays, with hidden characters spelled out.
    let payer: String?
    let region: String?

    init(_ estimate: QueryEstimate) {
        amount = estimate.scan == .unknown ? "Unknown amount" : estimate.scan.text.capitalizedStart
        price = estimate.cost?.text.capitalizedStart ?? "Cost unknown"
        isPriceUnknown = estimate.cost == nil
        payer = estimate.billingProject?.revealedName
        region = estimate.region?.revealedName
    }

    /// `nil` when the request costs nothing that the service would tell. Without an estimate, a statement for BigQuery still says that nobody knows.
    init?(_ request: ApprovalRequest) {
        if let estimate = request.estimate {
            self.init(estimate)
        } else if case .query = request.operation, case .bigQuery(let place) = request.connection.endpoint {
            self.init(QueryEstimate(billingProject: place.payingProject, region: place.location))
        } else { return nil }
    }

    /// For who hears it: `Reads up to 12 GiB. Cost unknown. Billed to acme. Region EU.`
    var spoken: String {
        ["Reads \(amount.prefix(1).lowercased() + amount.dropFirst()).", isPriceUnknown ? "Cost unknown." : "Costs \(price.prefix(1).lowercased() + price.dropFirst()).", payer.map { "Billed to \($0)." },
         region.map { "Region \($0)." }]
            .compactMap(\.self).joined(separator: " ")
    }

    /// For the log, one line for each. It was said before the statement ran, and it may not have run.
    var facts: [(label: String, value: String)] {
        let place = payer.map { ("Billed to", [$0, region].compactMap(\.self).joined(separator: ", ")) } ?? region.map { ("Region", $0) }
        return [("Estimate", "\(amount), \(price.prefix(1).lowercased() + price.dropFirst())"), place].compactMap(\.self)
    }
}

private extension String {
    var capitalizedStart: String { prefix(1).uppercased() + dropFirst() }
}
