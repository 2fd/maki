import DBCore
import Foundation

/// Why a request ended without a result: what the requester reads, and what stays in the activity log.
struct Refusal: Error {
    var error: AgentError
    var outcome: AuditOutcome
    /// When the user stopped it.
    var stop: AuditRecord.Stop?
    /// Nothing else of agents may run until the user looks at it: see `noticing`.
    var isAlarm = false

    /// D1 only says that a read changed the database when the change is saved (D1-2), whatever the read was for: a statement, a dump, or what a session does
    /// when it opens.
    func noticing(_ error: any Error) -> Refusal {
        guard case .server(let error)? = error as? DBError, error.code == ServerError.readChangedDatabase else { return self }
        var refusal = self
        refusal.isAlarm = true
        return refusal
    }

    /// Before or instead of the approval.
    static func denied(_ reason: DenialReason) -> Refusal { Refusal(error: AgentError(reason), outcome: .denied(reason)) }

    /// Rejected without asking the user (D4).
    static func blocked(_ code: AgentErrorCode, _ message: String, reasons: [String] = []) -> Refusal {
        Refusal(error: AgentError(code, message, reasons: reasons), outcome: .blocked(reasons: reasons.isEmpty ? [message] : reasons))
    }

    /// The parser of this app cannot read the statement, so it could never run.
    static func unreadable(_ message: String, at position: Int?) -> Refusal {
        let message = cut(message)
        return Refusal(error: AgentError(.syntaxError, message, server: ServerError(message: message, position: position)), outcome: .blocked(reasons: [message]))
    }

    static func failed(_ error: AgentError, log: String? = nil) -> Refusal {
        Refusal(error: error, outcome: .failed(message: cut(log ?? error.message)))
    }

    /// The session could not be opened, so nothing ran. The log has the details; the requester does not get them.
    static func connecting(_ error: any Error, hiding mask: ConnectionMask) -> Refusal {
        guard !Task.isCancelled else { return .denied(.requesterDisconnected) }
        let log = description(of: error, hiding: mask, isConnecting: true)
        let message: String
        switch error {
        // Written by the drivers, for example when the server has no read-only transactions (RO-3).
        case DBError.unsupported(let reason): return failed(AgentError(.unsupported, cut(reason)), log: log)
        case DBError.authentication: message = "The server rejected the credentials of the connection."
        case DBError.tls: message = "Could not make a secure connection to the server."
        case DBError.tunnel: message = "Could not open the SSH tunnel of the connection."
        case DBError.timeout, is DeadlineExceeded: message = "The server did not answer in time."
        case DBError.file: message = "The file of the connection cannot be used."
        case DBError.server(let server):
            let code = server.code.map { " with the code \(UntrustedText.singleLine($0, limit: 40))" } ?? ""
            message = "The server refused the session\(code)."
        default: message = "Could not connect to the server."
        }
        return failed(AgentError(.connectionFailed, "\(message) The details are in the activity of \(AppIdentity.appName)."), log: log)
    }

    /// The service does not accept a statement that nobody approved yet. What it says can be about the data, such as the names that it has, and an
    /// agent only gets that after an approval. So it only hears what is about its own text; the log has the rest.
    static func estimating(_ error: any Error, on connection: ConnectionConfig) -> Refusal {
        guard !Task.isCancelled else { return .denied(.requesterDisconnected) }
        let service = connection.serviceKind.displayName, app = AppIdentity.appName, mask = ConnectionMask(connection)
        let log = description(of: error, hiding: mask)
        switch error {
        case DBError.server(let server) where server.message.lowercased().hasPrefix("syntax error"):
            return failed(AgentError(.syntaxError, cut(server.message), server: ServerError(message: cut(server.message), code: server.code, position: server.position)), log: log)
        case DBError.server(let server):
            let code = server.code.map { UntrustedText.singleLine($0, limit: 40) }
            return failed(AgentError(.serverError, "\(service) does not accept the statement. It was not run, and the user was not asked.", reasons: [
                "It may use a name that does not exist, or that this connection cannot read. “\(AppIdentity.cliName) schema” gives the names.",
                "The answer of \(service) is in the activity of \(app).",
            ], server: ServerError(message: "The details are in the activity of \(app).", code: code, position: server.position)), log: log)
        case DBError.syntax(let message, let position):
            var refusal = unreadable(message, at: position)
            refusal.outcome = .blocked(reasons: [cut(log)])
            return refusal
        // The driver refused it. The agent wrote the names, or has to know them to write it again, and the log must not keep the ones of the connection (D7).
        case DBError.unsupported(let reason):
            return Refusal(error: AgentError(.blockedByPolicy, "The statement was not run.", reasons: [cut(reason)]), outcome: .blocked(reasons: [cut(log)]))
        case DBError.timeout, is DeadlineExceeded: return failed(AgentError(.timeout, "\(service) did not say in time what the statement reads. It was not run."), log: log)
        case is DBError: return .connecting(error, hiding: mask)
        default: return failed(AgentError(.internalError, "\(app) could not find out what the statement reads. It was not run."), log: log)
        }
    }

    /// The user stopped it, and what it was going to do is not done.
    static func stopped(_ noun: String, _ moment: String = "", log: String? = nil) -> Refusal {
        Refusal(error: AgentError(.stoppedByUser, "The user stopped the \(noun) in \(AppIdentity.appName)\(moment)."),
                outcome: .failed(message: cut(["The user stopped it\(moment).", log].compactMap(\.self).joined(separator: " "))), stop: .init())
    }

    /// The user stopped it, and nobody knows how far it got.
    static func stoppedHalfway(_ noun: String, _ effect: String, reasons: [String] = [], notes: [String] = [], log: String) -> Refusal {
        Refusal(error: AgentError(.outcomeUnknown, "The user stopped the \(noun) in \(AppIdentity.appName). \(effect) Do not send it again unless the user asks for it.", reasons: reasons),
                outcome: .outcomeUnknown(message: cut("The user stopped it. \(log)")), stop: .init(notes: notes))
    }

    /// The statement was already sent.
    static func running(_ error: any Error, of request: ApprovalRequest, timeout: Duration, isStopped: Bool) -> Refusal {
        let log = description(of: error, hiding: ConnectionMask(request.connection)), statementCount = request.assessment.statementCount
        let isUnknown = if case DBError.outcomeUnknown = error { true } else { false }
        if isStopped, !isAnswer(error) {
            // The drivers only say that it was cancelled when it had no effect, but that is about the last statement.
            let hasNoEffect = request.assessment.isAllowedReadOnly || (error.isCancellation && (statementCount == 1 || request.savesTogether))
            return hasNoEffect ? stopped("statement", log: log) : stoppedHalfway("statement", "It may have run, all of it or a part.", log: log)
        }
        guard isStopped || !Task.isCancelled else {
            return ended(AgentError(.requesterDisconnected), log: "It was running when the requester left or \(AppIdentity.appName) quit. \(log)", isUnknown: isUnknown)
        }
        var reply = switch error {
        case DBError.server(let server):
            AgentError(.serverError, cut(server.message), server: cut(server))
        case DBError.syntax(let message, let position):
            AgentError(.syntaxError, cut(message), server: ServerError(message: cut(message), position: position))
        case DBError.timeout, is DeadlineExceeded:
            AgentError(.timeout, "The statement was stopped after \(timeout.formatted(limitFormat)).")
        case DBError.outcomeUnknown:
            AgentError(.outcomeUnknown, "The server did not confirm the end of the statement. It may have run. Check before you repeat it.")
        case DBError.unsupported(let message), DBError.conflict(let message):
            AgentError(.unsupported, cut(message))
        case DBError.cancelled:
            AgentError(.serverError, "The statement was cancelled.")
        case is DBError:
            AgentError(.connectionFailed, "The connection to the server was lost.")
        default:
            AgentError(.internalError, "\(AppIdentity.appName) could not run the statement.")
        }
        if request.savesTogether, !request.assessment.isAllowedReadOnly, isAnswer(error) {
            reply.reasons.append("It ran in a transaction, so nothing was saved.")
        } else if statementCount > 1 {
            reply.reasons.append("The statements before the one that failed may have run.")
        }
        if request.savesTogether, case DBError.server(let server) = error, server.code == "25001" {
            reply.reasons.append("This statement cannot run in a transaction. With “--no-transaction” it runs without one, and the user sees it in red.")
        }
        return ended(reply, log: log, isUnknown: isUnknown)
    }

    /// It ended by itself, whatever else happened at the same time.
    static func isAnswer(_ error: any Error) -> Bool {
        switch error {
        case DBError.server, DBError.syntax, DBError.unsupported, DBError.conflict, DBError.file: true
        default: false
        }
    }

    static func ended(_ error: AgentError, log: String, isUnknown: Bool) -> Refusal {
        isUnknown ? Refusal(error: error, outcome: .outcomeUnknown(message: cut(log))) : failed(error, log: log)
    }

    static let limitFormat = Duration.UnitsFormatStyle(allowedUnits: [.minutes, .seconds, .milliseconds], width: .wide)
        .locale(Locale(identifier: "en_US"))

    /// A server can send a message of any size, and the reply has a limit.
    static func cut(_ text: String) -> String {
        let kept = text.unicodeScalars.prefix(4_000)
        return kept.endIndex == text.endIndex ? text : String(kept) + "…"
    }

    static func cut(_ error: ServerError) -> ServerError {
        ServerError(message: cut(error.message), code: error.code.map(cut), detail: error.detail.map(cut), hint: error.hint.map(cut),
                    position: error.position)
    }

    /// Only `DBError` promises to have no credentials (CON-9).
    static func description(of error: any Error, hiding mask: ConnectionMask, isConnecting: Bool = false) -> String {
        switch error {
        case let error as DBError: mask.message(of: error, isConnecting: isConnecting)
        case is DeadlineExceeded: "The time limit passed."
        default: "Unexpected error (\(type(of: error)))."
        }
    }
}
