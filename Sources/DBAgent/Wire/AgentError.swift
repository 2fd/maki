import DBCore
import Foundation

/// Stable codes: agents and scripts depend on the raw values.
public enum AgentErrorCode: String, Sendable, Hashable, CaseIterable {
    // The request itself.
    case malformedRequest = "malformed_request"
    case messageTooLarge = "message_too_large"
    /// Also when agent access is off for the connection.
    case connectionNotFound = "connection_not_found"
    /// The file of a dump or a restore cannot be used. Nothing was done.
    case invalidFile = "invalid_file"

    // The app cannot attend it.
    /// Nothing listens on the socket. Opening the app may help.
    case appNotRunning = "app_not_running"
    case appUnreachable = "app_unreachable"
    case unsupportedProtocol = "unsupported_protocol"
    case tooManyClients = "too_many_clients"

    // Refused. The statement did not run.
    case blockedByPolicy = "blocked_by_policy"
    case agentAccessPaused = "agent_access_paused"
    case denied
    case expired
    case queueFull = "queue_full"
    case connectionChanged = "connection_changed"
    case approvalMismatch = "approval_mismatch"
    /// It costs more than what the user approved, or the server does not refuse changes any more.
    case termsChanged = "terms_changed"
    case authenticationUnavailable = "authentication_unavailable"
    case appLocked = "app_locked"
    case requesterDisconnected = "requester_disconnected"

    /// The user approved it, and then stopped it. Nothing that it was going to do is done.
    case stoppedByUser = "stopped_by_user"

    // Approved, and then something failed.
    case connectionFailed = "connection_failed"
    case serverError = "server_error"
    case syntaxError = "syntax_error"
    case unsupported
    case timeout
    /// The file could not be read or written while the dump or the restore ran.
    case fileError = "file_error"
    /// The statement may or may not have run. Never retry it blindly.
    case outcomeUnknown = "outcome_unknown"
    case internalError = "internal_error"

    /// Exit status of the CLI (CLI-4).
    public var exitCode: Int32 {
        switch self {
        case .connectionFailed, .serverError, .syntaxError, .unsupported, .fileError, .internalError: 1
        case .malformedRequest, .messageTooLarge, .connectionNotFound, .invalidFile: 2
        case .denied, .expired, .queueFull, .connectionChanged, .approvalMismatch, .termsChanged, .authenticationUnavailable, .appLocked,
             .requesterDisconnected, .stoppedByUser: 3
        case .blockedByPolicy, .agentAccessPaused: 4
        case .appNotRunning, .appUnreachable, .unsupportedProtocol, .tooManyClients: 5
        case .timeout: 6
        case .outcomeUnknown: 7
        }
    }
}

public struct AgentError: Error, Sendable, Hashable {
    public var code: AgentErrorCode
    /// For the requester. Never has hosts, users or credentials of the connection.
    public var message: String
    /// More about it, such as why the policy refused the statement. Each one is a sentence.
    public var reasons: [String]
    /// What the server said about the statement.
    public var server: ServerError?
    public init(_ code: AgentErrorCode, _ message: String, reasons: [String] = [], server: ServerError? = nil) {
        self.code = code
        self.message = message
        self.reasons = reasons
        self.server = server
    }
}

extension AgentError: LocalizedError {
    public var errorDescription: String? { ([message] + reasons).joined(separator: " ") }
}

extension AgentError {
    init(_ reason: DenialReason) {
        let app = AppIdentity.appName
        self = switch reason {
        case .deniedByUser: AgentError(.denied, "The user denied the request.")
        case .expired: AgentError(.expired, "Nobody approved the request in time.")
        case .requesterDisconnected: AgentError(.requesterDisconnected, "The requester disconnected.")
        case .queueFull: AgentError(.queueFull, "Too many requests are waiting for approval. Try again later.")
        case .connectionChanged: AgentError(.connectionChanged, "The connection changed while the request was waiting. Send it again.")
        case .approvalMismatch: AgentError(.approvalMismatch, "The approval was for another request. Send it again.")
        case .termsChanged: AgentError(.termsChanged, "What the user approved was not true any more, such as how much it reads. It was not run. Send it again.")
        case .authenticationUnavailable: AgentError(.authenticationUnavailable, "\(app) could not authenticate the user.")
        case .agentAccessPaused: AgentError(.agentAccessPaused, "The CLI mode is paused in \(app).")
        case .appLocked: AgentError(.appLocked, "\(app) is locked.")
        }
    }
}
