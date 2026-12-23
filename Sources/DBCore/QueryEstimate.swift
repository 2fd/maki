import Foundation

/// What a session can say about a statement before it runs (BQ-2). Only what the service said: nothing here is a guess of the app.
public struct QueryEstimate: Sendable, Hashable, Codable {
    /// Data that it will read.
    public enum Scan: Sendable, Hashable, Codable {
        /// It reads this much, and never more.
        case atMost(Int64)
        /// It can read more.
        case atLeast(Int64)
        case unknown
    }

    public struct Cost: Sendable, Hashable, Codable {
        public var amount: Decimal
        /// ISO 4217, as in `USD`.
        public var currency: String
        public init(amount: Decimal, currency: String = "USD") { self.amount = amount; self.currency = currency }
    }

    public var scan: Scan
    /// At the public on-demand price. `nil` is "cost unknown", and never "free".
    public var cost: Cost?
    /// The project that pays.
    public var billingProject: String?
    public var region: String?
    /// What the service says that the statement does. A read-only session only runs what is `read` here and for `DBPolicy`.
    public var kind: StatementKind
    /// As the service calls it, like `SELECT` or `SCRIPT`.
    public var statementType: String?
    public var warnings: [StatementWarning]

    public init(scan: Scan = .unknown, cost: Cost? = nil, billingProject: String? = nil, region: String? = nil, kind: StatementKind = .unknown,
                statementType: String? = nil, warnings: [StatementWarning] = []) {
        self.scan = scan
        self.cost = cost
        self.billingProject = billingProject
        self.region = region
        self.kind = kind
        self.statementType = statementType
        self.warnings = warnings
    }
}

/// A session that can tell what a statement will read and cost without running it. The trial is free and changes nothing.
public protocol QueryEstimating: DatabaseSession {
    /// Throws what the service would answer to the statement, such as a syntax error.
    func estimate(_ text: String) async throws -> QueryEstimate
}
