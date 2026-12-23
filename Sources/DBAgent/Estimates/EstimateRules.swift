import DBCore
import Foundation

/// What the rules of a connection say about an estimate, without the user (BQ-3, BQ-4).
enum EstimateRules {
    static func check(_ estimate: QueryEstimate, on connection: ConnectionConfig) throws(Refusal) {
        let service = connection.serviceKind.displayName
        guard connection.agentAccess == .readWrite || estimate.kind == .read else {
            let type = estimate.statementType.map { "calls it \(UntrustedText.singleLine($0, limit: 60).replacing("_", with: " "))" } ?? "does not say that it only reads"
            throw .blocked(.blockedByPolicy, "Agents can only read from this connection, and this statement was not run.", reasons: ["\(service) \(type)."])
        }
        let limit = connection.maximumBytesPerQuery
        guard let bytes = estimate.scan.bytes, bytes > limit else { return }
        // Two sizes that look the same would not explain anything.
        let amount = ByteText.size(bytes) == ByteText.size(limit) ? "a little more than that" : estimate.scan.text
        throw .blocked(.blockedByPolicy, "The statement reads more than this connection allows, and it was not run.", reasons: [
            "The limit is \(ByteText.size(limit)) for each query, and it would read \(amount).",
            "Read fewer columns or partitions: a LIMIT does not make it read less. Only the user can change the limit, in \(AppIdentity.appName).",
        ])
    }

    /// Whether what the user approved is still true. Tables grow while a request waits, and a bit more is the same query.
    static func stillHolds(_ approved: QueryEstimate, given now: QueryEstimate) -> Bool {
        guard now.kind == approved.kind, now.billingProject == approved.billingProject, now.region == approved.region else { return false }
        if let cost = approved.cost {
            guard let price = now.cost, price.currency == cost.currency, price.amount <= allowance(over: cost.amount) else { return false }
        }
        guard now.warnings.allSatisfy({ $0.severity == .info || approved.warnings.contains($0) }) else { return false }
        return switch (approved.scan, now.scan) {
        // The user knew that it could be anything.
        case (.unknown, _): true
        case (.atMost(let known), .atMost(let bytes)), (.atLeast(let known), .atMost(let bytes)), (.atLeast(let known), .atLeast(let bytes)): bytes <= allowance(over: known)
        case (.atMost, .atLeast), (.atMost, .unknown), (.atLeast, .unknown): false
        }
    }

    /// A tenth more, or a cent: what the panel shows has no smaller parts.
    private static func allowance(over amount: Decimal) -> Decimal { amount + max(amount / 10, 0.01) }

    /// A tenth more, or something that costs a fraction of a cent.
    private static func allowance(over bytes: Int64) -> Int64 {
        let (sum, isTooLarge) = bytes.addingReportingOverflow(max(bytes / 10, 256 << 20))
        return isTooLarge ? .max : sum
    }
}

extension StatementAssessment {
    /// With what the service says that the statement does, where that is worse than what this app understood.
    func completed(with estimate: QueryEstimate) -> StatementAssessment {
        var complete = self
        if estimate.kind.danger > kind.danger { complete.kind = estimate.kind }
        complete.warnings += estimate.warnings.filter { !warnings.contains($0) }.map { StatementWarning(severity: $0.severity, message: Refusal.cut($0.message)) }
        return complete
    }
}

private extension StatementKind {
    var danger: Int {
        switch self {
        case .read: 0
        case .write: 1
        case .schemaChange: 2
        case .administration: 3
        case .unknown: 4
        }
    }
}

// MARK: For people

extension QueryEstimate.Scan {
    var bytes: Int64? {
        switch self {
        case .atMost(let bytes), .atLeast(let bytes): bytes
        case .unknown: nil
        }
    }

    /// `up to 12 GiB`
    public var text: String {
        switch self {
        case .atMost(let bytes): "up to \(ByteText.size(bytes))"
        case .atLeast(let bytes): "\(ByteText.size(bytes)) or more"
        case .unknown: "an unknown amount of data"
        }
    }
}

extension QueryEstimate.Cost {
    /// `about $0.07`, `less than $0.01`
    public var text: String {
        guard amount >= 0.01 else { return "less than \(Self.money(0.01, currency))" }
        return "about \(Self.money(amount, currency))"
    }

    private static func money(_ amount: Decimal, _ currency: String) -> String {
        let number = amount.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
        return currency == "USD" ? "$\(number)" : "\(number) \(UntrustedText.singleLine(currency, limit: 8))"
    }
}
