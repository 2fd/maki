import DBCore
import Foundation

extension Refusal {
    /// A dump or a restore that was approved and did not reach its end.
    ///
    /// - Parameter isHeard: false when the requester left or the app quits. Only in the second case somebody reads the error.
    /// - Parameter isStopped: the user stopped it.
    static func transferring(_ error: any Error, of request: ApprovalRequest, progress: DumpProgress, timeout: Duration?, isHeard: Bool, isStopped: Bool) -> Refusal {
        let mask = ConnectionMask(request.connection)
        let isRestore = if case .restore = request.operation { true } else { false }
        let noun = isRestore ? "restore" : "dump"
        let hasStarted = progress.bytes > 0 || progress.completedObjects > 0
        let log = description(of: error, hiding: mask, isConnecting: !hasStarted)

        if isStopped, !isRestore { return stopped(noun, log: log) }
        if isRestore, isCut(error, hasStarted: hasStarted, isHeard: isHeard) {
            if isStopped { return stoppedHalfway(noun, "Part of it may be in the database.", reasons: [distance(progress)].compactMap(\.self), log: log) }
            let cause = if case is DeadlineExceeded = error { stopped(noun, after: timeout) } else { "The server did not confirm the end of the restore." }
            let reply = AgentError(.outcomeUnknown, "\(cause) Part of it may be in the database. Check before you repeat it.",
                                   reasons: [distance(progress)].compactMap(\.self))
            return ended(reply, log: isHeard ? log : leaving(log), isUnknown: true)
        }
        guard isHeard else {
            return ended(AgentError(.appUnreachable, "\(AppIdentity.appName) stopped the \(noun) before its end."), log: leaving(log), isUnknown: false)
        }

        var reply: AgentError
        switch error {
        case DBError.server(let server):
            // At first it may be about the login, and then it can name the server and the user.
            reply = AgentError(.serverError, cut(hasStarted ? server.message : mask.message(of: .connection(server.message))), server: hasStarted ? cut(server) : nil)
        case DBError.connection, DBError.authentication, DBError.tls, DBError.tunnel, DBError.timeout:
            guard hasStarted else { return connecting(error, hiding: mask) }
            reply = AgentError(.connectionFailed, "The connection to the server was lost.")
        case DBError.outcomeUnknown, DBError.protocolViolation: reply = AgentError(.connectionFailed, "The connection to the server was lost.")
        case is DeadlineExceeded: reply = AgentError(.timeout, stopped(noun, after: timeout))
        case DBError.syntax(let message, _): reply = AgentError(.syntaxError, cut(message))
        case DBError.unsupported(let message), DBError.conflict(let message): reply = AgentError(.unsupported, cut(message))
        // It can be the file of the database, whose path is not for agents.
        case DBError.file(let message): reply = AgentError(.fileError, cut(mask.message(of: .file(message))))
        case DBError.cancelled, is CancellationError: reply = AgentError(.serverError, "The \(noun) was cancelled.")
        default: reply = AgentError(.internalError, "\(AppIdentity.appName) could not finish the \(noun).")
        }
        // Unless the server undoes it (DMP-9).
        let left: String? = switch request.connection.serviceKind.restoreUndo {
        case .whole, .unlessWarned, .onlyFailures: nil
        case .inParts: "A part of what was restored before the error may still be in the database."
        case .nothing: "What was restored before the error is still in the database."
        }
        if isRestore, hasStarted, let left {
            reply.reasons.append(left)
            if let distance = distance(progress) { reply.reasons.append(distance) }
        }
        return ended(reply, log: log, isUnknown: false)
    }

    /// Nobody knows what the server did with the part that it got.
    private static func isCut(_ error: any Error, hasStarted: Bool, isHeard: Bool) -> Bool {
        switch error {
        case DBError.outcomeUnknown, DBError.cancelled, is DeadlineExceeded, is CancellationError: true
        case DBError.connection, DBError.authentication, DBError.tls, DBError.tunnel, DBError.timeout, DBError.protocolViolation: hasStarted
        default: !isHeard && hasStarted
        }
    }

    private static func leaving(_ log: String) -> String { "It was running when the requester left or \(AppIdentity.appName) quit. \(log)" }

    private static func stopped(_ noun: String, after timeout: Duration?) -> String {
        "The \(noun) was stopped" + (timeout.map { " after \($0.formatted(limitFormat))" } ?? "") + "."
    }

    private static func distance(_ progress: DumpProgress) -> String? {
        guard progress.completedObjects > 0 || progress.totalObjects != nil else { return nil }
        return "It had finished \(progress.completedObjects)" + (progress.totalObjects.map { " of \($0)" } ?? "") + " objects."
    }
}
