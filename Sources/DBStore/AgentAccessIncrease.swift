import DBCore

/// A change that lets agents do more than before, or that lets a query cost more.
public struct AgentAccessIncrease: Sendable, Hashable {
    public enum Part: Sendable, Hashable, CaseIterable {
        /// Some action of `agentAccess` has more permission (SEC-2).
        case access
        /// BigQuery can read more for each query (BQ-3).
        case byteLimit
        /// The approval window suggests a longer time, so the same finger approves more (APR-9).
        case duration
        /// Agents had a login of their own, and now they have another one or the one of the user (D13).
        case login
    }

    /// The connection as it will be.
    public var connection: ConnectionConfig
    /// What agents could do until now. New connections count as `.readOnly`, which is what they get by default (D3).
    public var current: AgentAccess
    /// Never empty when somebody is asked to confirm it.
    public var parts: Set<Part>
    /// What the approval window will suggest.
    public var duration: ApprovalDuration

    /// - Parameters:
    ///   - old: `nil` for a new connection.
    ///   - standard: what the approval window suggests for a connection that does not say it.
    init(from old: ConnectionConfig?, to new: ConnectionConfig, standard: ApprovalDuration) {
        connection = new
        current = Self.access(of: old)
        parts = Self.parts(from: old, to: new, standard: standard)
        duration = new.suggestedDuration(standard: standard)
    }

    /// The form of the connection tells the user about the same ones.
    static func parts(from old: ConnectionConfig?, to new: ConnectionConfig, standard: ApprovalDuration) -> Set<Part> {
        var parts: Set<Part> = []
        if new.agentAccess.exceeds(access(of: old)) { parts.insert(.access) }
        // Only BigQuery has the limit. What another kind of connection says about it was never in use.
        if new.serviceKind == .bigquery, new.maximumBytesPerQuery > (old?.serviceKind == .bigquery ? old?.maximumBytesPerQuery : nil) ?? QueryLimits.defaultBytesPerQuery { parts.insert(.byteLimit) }
        if new.suggestedDuration(standard: standard) > old?.approvalDuration ?? standard { parts.insert(.duration) }
        if let known = old?.agentCredentials, known != new.agentCredentials { parts.insert(.login) }
        return parts
    }

    private static func access(of old: ConnectionConfig?) -> AgentAccess { old?.agentAccess ?? .readOnly }
}
