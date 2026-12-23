import DBCore

/// Calls that reach the demo server. `DemoBehavior` can slow down or break each one.
public enum DemoOperation: String, Sendable, Hashable, CaseIterable {
    case connect, ping, execute, listDatabases, useDatabase, listSchemas, listObjects, describe, browse, count, apply
    case scanKeys, readKey, mutate
    /// Only BigQuery does it.
    case estimate
}

/// How the demo server answers, to produce loading and error states.
public struct DemoBehavior: Sendable, Hashable {
    /// Wait before each answer.
    public var delay: Duration
    /// Replaces `delay` for some operations. A long one gives a loading state that lasts until the call is cancelled.
    public var delays: [DemoOperation: Duration]
    /// Thrown after the wait. As in a real driver, `.connection` and `.outcomeUnknown` also drop the session.
    public var failures: [DemoOperation: DBError]
    /// What BigQuery says of every statement before it runs. `nil` looks at the statement and at the tables of the demo.
    public var estimate: QueryEstimate?

    public init(delay: Duration = .zero, delays: [DemoOperation: Duration] = [:], failures: [DemoOperation: DBError] = [:], estimate: QueryEstimate? = nil) {
        self.delay = delay
        self.delays = delays
        self.failures = failures
        self.estimate = estimate
    }
}
