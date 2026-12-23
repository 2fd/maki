import DBCore
import Foundation

/// What a run reads and costs, where the service charges for it and can say it before (BQ-2). BigQuery itself stops a statement at the limit of the
/// connection, so what nobody knows is not more than that.
struct RunCost: Sendable, Equatable {
    /// A query over this costs more than half a cent, which is worth a question. The usual limit of a connection is the same.
    static let unquestioned = QueryLimits.defaultBytesPerQuery
    /// A longer script would take too long to ask about.
    static let maximumStatements = 40

    /// One for each statement. `nil` when the service could not say it, as when it uses a table that an earlier statement makes. Then nobody knows what it costs: the
    /// limit is of what it reads, and not of what a view can spend in a model.
    let estimates: [QueryEstimate?]
    /// Of the connection, for each statement.
    let limit: Int64

    var decision: SafeModeGate {
        if let bytes = overLimit.compactMap({ estimates[$0]?.scan.leastBytes }).max() {
            let size = ByteText.size(bytes), most = ByteText.size(limit)
            return .refused(["It reads \(size == most ? "a bit more than \(most)" : size), and this connection allows \(most) for each query.",
                             "Read fewer columns or partitions, or change the limit in the connection settings. A LIMIT does not make it read less."])
        }
        let doubts = estimates.compactMap(\.self).filter(\.isWithoutLimit)
        guard mostBytes > Self.unquestioned || !doubts.isEmpty || estimates.contains(nil) else { return .allowed }
        return .needsConfirmation([summary] + doubts.flatMap(\.cautions).reduce(into: []) { if !$0.contains($1) { $0.append($1) } })
    }

    /// The statements that the service would refuse, by their place.
    var overLimit: [Int] { estimates.indices.filter { (estimates[$0]?.scan.leastBytes ?? 0) > limit } }

    /// `It reads up to 12 GiB, about $0.07 at the on-demand price, billed to “acme” in US.`
    var summary: String {
        let isOne = estimates.count == 1
        let amount = estimates.contains { $0?.isWithoutLimit == true && $0?.scan.mostBytes == nil } ? "Nobody knows how much \(isOne ? "it reads" : "they read")" : "\(isOne ? "It reads" : "Together they read") up to \(ByteText.size(mostBytes))"
        let place = estimates.compactMap(\.self).first
        return "\(amount), \(price)" + (place?.billingProject.map { ", billed to “\($0.revealed(to: 60))”" } ?? "") + (place?.region.map { " in \($0.revealed(to: 40))" } ?? "") + "."
    }

    /// Only when all of them have one.
    private var price: String {
        let costs = estimates.map { $0?.cost }, currency = costs.first??.currency
        guard !costs.isEmpty, costs.allSatisfy({ $0 != nil && $0?.currency == currency }), let currency else { return "cost unknown" }
        let amount = costs.compactMap { $0?.amount }.reduce(0, +)
        guard amount >= 0.01 else { return "less than one cent" }
        let number = amount.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
        return "about \(currency == "USD" ? "$\(number)" : "\(number) \(currency)") at the on-demand price"
    }

    private var mostBytes: Int64 {
        estimates.reduce(0) { sum, estimate in
            let bytes = switch estimate?.scan {
            case .atMost(let bytes): bytes
            case .atLeast(let bytes): max(bytes, limit)
            // It has nothing to read, as in `SELECT 1`.
            case .unknown: Int64(0)
            case nil: limit
            }
            let (total, isTooLarge) = sum.addingReportingOverflow(max(bytes, 0))
            return isTooLarge ? .max : total
        }
    }
}

private extension QueryEstimate {
    var cautions: [String] { warnings.filter { $0.severity != .info }.map(\.message) }

    /// It reads outside of BigQuery, or runs something whose cost nobody can tell.
    /// A view that sends its rows to a model says how much it reads, and only the cost is missing.
    var isWithoutLimit: Bool {
        if case .atMost = scan, cost != nil { return false }
        return !cautions.isEmpty
    }
}

private extension QueryEstimate.Scan {
    var mostBytes: Int64? { if case .atMost(let bytes) = self { bytes } else { nil } }

    var leastBytes: Int64? {
        switch self {
        case .atMost(let bytes), .atLeast(let bytes): bytes
        case .unknown: nil
        }
    }
}

extension CheckedRun {
    /// With what it costs, after the rules of the connection. The worst of both counts.
    func priced(_ cost: RunCost) -> CheckedRun {
        switch (gate, cost.decision) {
        case (.refused, _), (_, .allowed): self
        case (_, .refused(let reasons)): with(.refused(reasons), concerned: cost.overLimit.filter(statements.indices.contains).map { statements[$0] })
        case (.allowed, .needsConfirmation(let reasons)): with(.needsConfirmation(reasons), concerned: statements)
        case (.needsConfirmation(let rules), .needsConfirmation(let reasons)): with(.needsConfirmation(rules + reasons), concerned: statements)
        }
    }

    private func with(_ gate: SafeModeGate, concerned: [QueryStatement]) -> CheckedRun {
        CheckedRun(statements: statements, kinds: kinds, gate: gate, concerned: concerned, mode: mode, mistake: mistake)
    }
}

private extension DBError {
    /// The service does not accept the statement: it costs nothing, and it says why when it runs. Any other failure is of the trial, such as too many requests,
    /// and says nothing about the statement. https://docs.cloud.google.com/bigquery/docs/error-messages
    var isRefusalOfStatement: Bool {
        switch self {
        case .syntax, .unsupported: true
        case .server(let error): ["invalidQuery", "invalid", "notFound", "accessDenied"].contains(error.code)
        default: false
        }
    }
}

extension SessionLink {
    /// What the statements read and cost, without running them.
    func cost(of statements: [QueryStatement], limit: Int64, in scope: Scope) async -> RunCost {
        let texts = statements.map(\.text), unknown = RunCost(estimates: statements.map { _ in nil }, limit: limit)
        guard texts.count <= RunCost.maximumStatements else { return unknown }
        return await (try? read(in: scope) { session in
            guard let session = session as? any QueryEstimating else { return unknown }
            var estimates: [QueryEstimate?] = []
            for text in texts {
                do { estimates.append(try await session.estimate(text)) } catch {
                    switch error {
                    case DBError.connection: throw error
                    // The ones after the first may need what an earlier one makes.
                    case let error as DBError where error.isRefusalOfStatement && estimates.isEmpty: estimates.append(QueryEstimate(scan: .atMost(0)))
                    default: estimates.append(nil)
                    }
                    try Task.checkCancellation()
                }
            }
            return RunCost(estimates: estimates, limit: limit)
        }) ?? unknown
    }
}
