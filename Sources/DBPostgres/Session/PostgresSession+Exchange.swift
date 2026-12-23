import DBCore
import DBNet
import Foundation

/// Messages to send together, up to the one that makes the server answer ReadyForQuery.
struct Request {
    var messages: Data
    /// Rows kept of each statement; the rest is read and dropped.
    var rowLimit: Int?
    /// Whether nothing is lost when the server cancels the statement to skip the rows over the limit.
    var canStopEarly = false
    var interruptibility = PostgresSession.Interruptibility.cancelOnServer
    /// Whether it may have changed something if the connection drops before the answer (ENG-4).
    var mayHaveEffects = false
    var expectsResult = true
    /// The rows for a `COPY … FROM STDIN`. Without them, it is refused.
    var rows: CopyRows?

    init(_ messages: Data, rowLimit: Int? = nil, canStopEarly: Bool = false,
         interruptibility: PostgresSession.Interruptibility = .cancelOnServer, mayHaveEffects: Bool = false, expectsResult: Bool = true) {
        self.messages = messages
        self.rowLimit = rowLimit
        self.canStopEarly = canStopEarly
        self.interruptibility = interruptibility
        self.mayHaveEffects = mayHaveEffects
        self.expectsResult = expectsResult
    }
}

extension PostgresSession {
    /// SQLSTATE `query_canceled`.
    private static let cancelledCode = "57014"
    /// How long the server has to react to a cancel request before the connection is given up.
    private static let cancelPatience = Duration.seconds(10)
    /// The same for a read that only has to stop at the row limit. In a read-only session nothing is lost with the connection.
    private static let earlyStopPatience = Duration.seconds(2)
    private static let cancelInterval = Duration.seconds(1)
    /// Reading the rest of a result that is a bit over the limit is faster than cancelling it.
    private static let earlyStopDelay = Duration.milliseconds(150)
    static let copyMessage = "COPY … FROM STDIN and COPY … TO STDOUT are not supported. Use psql for them."

    /// Sends a request and reads until the server is ready for the next one. Errors of the server come inside the response; when
    /// this throws, the request was not sent, or the user interrupted it, or the connection is closed.
    func exchange(_ request: Request, on connection: PostgresConnection) async throws -> Response {
        if request.interruptibility != .none { try throwIfInterrupted() }
        let id = nextID()
        var collector = ResponseCollector(rowLimit: request.rowLimit, types: types)
        var isStoppedEarly = false
        var sending: Task<Void, Never>?
        // The server ignores what it gets after an error, so it does not matter where this stops.
        defer { sending?.cancel() }
        activity = .answering(id: id, connection, request.interruptibility)
        do {
            try await connection.send(request.messages)
            reading: while true {
                switch try collector.take(try await connection.receive()) {
                case .proceed: continue
                case .finished: break reading
                case .reachedRowLimit:
                    guard request.canStopEarly, connection.backendKey != nil else { continue }
                    isStoppedEarly = true
                    stopAtRowLimit()
                case .copyIn where request.rows != nil && sending == nil: sending = Task.detached { [stream = connection.stream] in await request.rows?.send(to: stream) }
                case .copyIn: try await connection.send(try FrontendMessage.copyFail(Self.copyMessage))
                case .copyOut: stopOnServer()
                }
            }
            guard !request.expectsResult || collector.response.hasOutcome else {
                throw DBError.protocolViolation("The server did not answer the statement.")
            }
        } catch {
            activity = nil
            connection.close()
            await finishCancelling()
            if isStoppedEarly {
                collector.finishTruncatedStatement()
                return collector.response
            }
            // The server says why before it hangs up, for example when it shuts down.
            if collector.response.error?.isFatal == true { return collector.response }
            throw explain(error, request)
        }
        activity = nil
        await finishCancelling()

        // Besides the cancellation, this may be a failure in a row over the limit, which nobody will see.
        if isStoppedEarly, collector.response.error != nil {
            collector.finishTruncatedStatement()
            var response = collector.response
            response.error = nil
            return response
        }
        if collector.response.error?.code == Self.cancelledCode, !collector.response.hasClientCopy || request.rows != nil { try throwIfInterrupted() }
        return collector.response
    }

    /// Why a request has no answer.
    private func explain(_ error: any Error, _ request: Request) -> DBError {
        let error = error as? DBError ?? .connection("The connection failed.")
        guard request.mayHaveEffects else { return interruption ?? error }
        if interruption != nil {
            return .outcomeUnknown("The server did not confirm the cancellation. The statement may have run.")
        }
        return switch error {
        case .protocolViolation(let message): .protocolViolation("\(message) The statement may have run.")
        default: .outcomeUnknown("\(error.localizedDescription) The statement may have run.")
        }
    }

    // MARK: Cancelling

    func stopOnServer() { askToStop(after: .zero, patience: Self.cancelPatience) {} }

    /// A server that goes on sending rows does nothing with the request. The next read-only statement gives it the limit instead.
    private func stopAtRowLimit() {
        askToStop(after: Self.earlyStopDelay, patience: purpose.isReadOnly ? Self.earlyStopPatience : Self.cancelPatience) { [target] in target.rememberThatItIgnoresCancelling() }
    }

    /// Asks the server to cancel what it is running, again and again until it answers: a request that arrives before the
    /// statement does nothing. If it never works, closes the connection.
    private func askToStop(after delay: Duration, patience: Duration, onFailure: @escaping @Sendable () -> Void) {
        guard case .answering(let id, let connection, _) = activity, canceller == nil, let request = cancelRequest(for: connection) else { return }
        canceller = Task {
            try? await Task.sleep(for: delay)
            var deadline: ContinuousClock.Instant?
            while isAnswering(id) {
                await request.send()
                guard isAnswering(id) else { return }
                // Counted from the first one that arrived: the way to the server may be slow.
                if let deadline, .now >= deadline {
                    onFailure()
                    return connection.close()
                }
                deadline = deadline ?? .now + patience
                try? await Task.sleep(for: Self.cancelInterval)
            }
        }
    }

    private func isAnswering(_ id: Int) -> Bool {
        if case .answering(id, _, _) = activity { true } else { false }
    }

    /// Waits for a request on its way, which could otherwise cancel the next statement.
    private func finishCancelling() async {
        guard let canceller else { return }
        canceller.cancel()
        await canceller.value
        self.canceller = nil
    }
}

private extension Response {
    var hasOutcome: Bool { !results.isEmpty || error != nil || isEmptyQuery }
}
