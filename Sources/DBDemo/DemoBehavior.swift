import DBCore

/// Calls that reach the demo server. `DemoBehavior` can slow down or break each one.
public enum DemoOperation: String, Sendable, Hashable, CaseIterable {
    case connect, ping, execute, listDatabases, useDatabase, listSchemas, listObjects, describe, browse, count, apply
    case scanKeys, readKey, mutate
}

/// How the demo server answers, to produce loading and error states.
public struct DemoBehavior: Sendable, Hashable {
    /// Wait before each answer.
    public var delay: Duration
    /// Replaces `delay` for some operations. A long one gives a loading state that lasts until the call is cancelled.
    public var delays: [DemoOperation: Duration]
    /// Thrown after the wait. As in a real driver, `.connection` and `.outcomeUnknown` also drop the session.
    public var failures: [DemoOperation: DBError]

    public init(delay: Duration = .zero, delays: [DemoOperation: Duration] = [:], failures: [DemoOperation: DBError] = [:]) {
        self.delay = delay
        self.delays = delays
        self.failures = failures
    }
}
