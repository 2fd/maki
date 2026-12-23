import DBCore
import DBLanguage
import DBNet
import Foundation

/// The connection of a session: runs one operation at a time, stops it on request, and connects again when needed.
///
/// Rules: nothing is sent twice (ENG-4), and a connection whose last reply is unknown is closed, never reused.
actor MongoLink {
    enum Step {
        /// Does not depend on earlier commands, so the link may connect again before sending it.
        case first
        /// Depends on the server state of the previous command, such as a cursor or a transaction.
        case next
        /// Runs even after a cancellation, and nothing interrupts it before the limit.
        case always(within: Duration)
    }

    /// What it means to lose the reply, or to stop the command halfway.
    enum Effect {
        /// Nobody has to check anything: reads of the app itself, and writes that a transaction undoes.
        case harmless
        /// A read of the user.
        case read
        /// Several documents may have changed already, because outside a transaction nothing undoes them.
        case write
        /// A write of a restore, which counts what was done and says by itself how far it got.
        case counted
        /// The end of a transaction. All of it was saved or nothing was, and only the reply says which.
        case commit
    }

    /// Hands commands to the link during one `run`.
    struct Operation: Sendable {
        fileprivate let link: MongoLink
        fileprivate let id: Int
        /// When the caller wants an answer. The server gets it as `maxTimeMS`.
        let deadline: ContinuousClock.Instant?

        /// What is left until `deadline`. At least 1, because 0 means no limit.
        var maxTimeMS: MongoValue? {
            deadline.map { deadline in
                let remaining = ContinuousClock.now.duration(to: deadline) / Duration.milliseconds(1)
                return .int32(Int32(max(1, min(remaining, Double(Int32.max)))))
            }
        }

        /// The reply of a command that succeeded.
        /// - Throws: `ServerFailure` when the server rejects it; otherwise `DBError`.
        func call(_ command: MongoDocument, database: String, _ step: Step, _ effect: Effect) async throws -> MongoDocument {
            try await link.call(command, database: database, step, effect, operation: id).document
        }

        /// The same for a read whose documents are wanted as they travel.
        func read(_ command: MongoDocument, database: String, _ step: Step) async throws -> WireMessage.Reply {
            try await link.call(command, separatesBatch: true, database: database, step, .harmless, operation: id)
        }

        /// The same for a write. The documents go as they are in the field `name`.
        func send(_ documents: RawDocuments, as name: String, in command: MongoDocument, database: String, _ effect: Effect) async throws -> MongoDocument {
            try await link.call(command, documents: (name, documents), database: database, .first, effect, operation: id).document
        }

        /// Throws when the operation has to stop, for work that sends nothing for a while.
        func checkInterruption() async throws { try await link.checkInterruption() }
    }

    private struct Running {
        let id: Int
        var interruption: DBError?
        /// A command that may be stopped is waiting for its reply.
        var isInterruptible = false
        var stopper: Task<Void, Never>?
        var opening: Task<(MongoDialer, MongoConnection), any Error>?
    }

    /// Networks drop idle connections without telling, for example while the Mac sleeps. A connection that was idle for
    /// longer is tested first, because after sending a statement it is too late to connect again.
    private static let trustedIdleTime = Duration.seconds(30)
    private static let testTimeout = Duration.seconds(5)
    /// To ask the server to stop, and again for it to answer. After that, closing the connection stops the work.
    private static let stopTimeout = Duration.seconds(5)
    /// The server applies the time limit too, and its answer keeps the connection usable.
    private static let timeoutGrace = Duration.milliseconds(500)

    private var dialer: MongoDialer
    private var connection: MongoConnection
    private let purpose: SessionPurpose
    private var isClosed = false
    private var primaryMoved = false
    private var lastUse = ContinuousClock.now

    private var running: Running?
    private var lastID = 0
    private var isBusy = false
    private var waiting: [(id: Int, continuation: CheckedContinuation<Void, any Error>)] = []

    init(dialer: MongoDialer, connection: MongoConnection, purpose: SessionPurpose) {
        self.dialer = dialer
        self.connection = connection
        self.purpose = purpose
    }

    var isAlive: Bool { !isClosed && connection.socket.isOpen }
    var server: ServerDescription { connection.server }

    /// Says that reads do not go where `readPreference` asks. One connection serves reads and writes, and only the primary
    /// takes writes.
    var readNotice: String? {
        let mode = dialer.options.readPreference.mode
        guard !purpose.isReadOnly, !dialer.options.isDirect, connection.server.role == .primary, mode != .primary, mode != .primaryPreferred else { return nil }
        return "This was read from the primary: readPreference=\(mode.rawValue) does not apply while the connection can write. Set the connection to Read-only to apply it."
    }

    // MARK: Operations

    func run<Result: Sendable>(timeout: Duration? = nil, _ work: @Sendable (Operation) async throws -> Result) async throws -> Result {
        try await takeTurn()
        defer { passTurn() }
        lastID += 1
        let id = lastID
        running = Running(id: id)
        defer { running = nil }

        let timer = timeout.map { timeout in
            Task {
                try await Task.sleep(for: timeout + Self.timeoutGrace)
                interrupt(id, .timeout("The query took longer than \(Self.text(of: timeout)) and was stopped."))
            }
        }
        defer { timer?.cancel() }
        let operation = Operation(link: self, id: id, deadline: timeout.map { .now + $0 })
        do {
            return try await withTaskCancellationHandler {
                try await work(operation)
            } onCancel: {
                Task { await self.interrupt(id, .cancelled) }
            }
        } catch let failure as ServerFailure {
            throw failure.dbError
        } catch let error as DBError {
            if case .protocolViolation = error { connection.socket.close() }
            throw error
        }
    }

    func cancel() {
        if let running { interrupt(running.id, .cancelled) }
    }

    func close() {
        isClosed = true
        running?.opening?.cancel()
        connection.socket.close()
    }

    private func interrupt(_ id: Int, _ reason: DBError) {
        guard running?.id == id, running?.interruption == nil else { return }
        running?.interruption = reason
        running?.opening?.cancel()
        guard running?.isInterruptible == true else { return }
        running?.stopper = Task { [dialer, connection] in
            let isStopping = try? await withTimeout(Self.stopTimeout, "") { try await dialer.stopWork(of: connection) }
            if isStopping == true { try? await Task.sleep(for: Self.stopTimeout) }
            // Cancelled when the reply arrives. Servers stop the work of clients that hang up.
            if !Task.isCancelled { connection.socket.close() }
        }
    }

    // MARK: Commands

    fileprivate func call(_ command: MongoDocument, documents: (name: String, content: RawDocuments)? = nil, separatesBatch: Bool = false,
                          database: String, _ step: Step, _ effect: Effect, operation id: Int) async throws -> WireMessage.Reply {
        guard running?.id == id else { throw DBError.cancelled }
        var command = command
        var limit: Duration?
        switch step {
        case .first:
            if purpose.isReadOnly, let violation = ReadOnlyGuard.violation(in: command) { throw DBError.unsupported(violation) }
            try checkInterruption()
            try await prepareConnection()
            try checkInterruption()
            if let preference = readPreference(for: command) { command["$readPreference"] = .document(preference) }
        case .next:
            try checkInterruption()
            // Part of the statement was already sent.
            guard connection.socket.isOpen else { throw lost(DBError.connection("The server closed the connection."), effect) }
        case .always(let within): limit = within
        }
        let connection = connection
        guard connection.socket.isOpen else { throw DBError.connection("The connection was lost.") }
        dialer.options.concerns.complete(&command)
        let request = try connection.socket.request(command, database: database, documents: documents,
                                                    maximumDocumentSize: connection.server.maximumDocumentSize)

        // Its own task: when the caller is cancelled, the reply must still be read or the stream would be out of step.
        let exchange = Task { [limit] in
            try await withTimeout(limit, "The server did not answer in time.") {
                try await connection.socket.exchange(request, separatesBatch: separatesBatch)
            }
        }
        running?.isInterruptible = limit == nil
        let result = await exchange.result
        running?.isInterruptible = false
        // Finish it before anything else runs here: it looks for whatever this connection is doing.
        if let stopper = running?.stopper {
            stopper.cancel()
            await stopper.value
            running?.stopper = nil
        }
        lastUse = .now

        switch result {
        case .success(let reply):
            let document = reply.document
            if WriteOutcome.tellsThatThePrimaryMoved(document) { primaryMoved = true }
            if effect == .write, let failure = WriteOutcome.interruption(in: document) { throw WriteOutcome.unknown(because: failure, in: document) }
            guard let failure = ServerFailure(reply: document) else { return reply }
            // Whatever the server says after being told to stop, it is because of that.
            if effect == .read || effect == .harmless || effect == .counted, let interruption = running?.interruption { throw interruption }
            throw failure
        case .failure(let error): throw lost(error, effect)
        }
    }

    private static func text(of duration: Duration) -> String {
        duration.formatted(.units(allowed: [.minutes, .seconds, .milliseconds], width: .wide).locale(Locale(identifier: "en_US")))
    }

    fileprivate func checkInterruption() throws {
        if let interruption = running?.interruption { throw interruption }
        if Task.isCancelled { throw DBError.cancelled }
    }

    /// The command was sent, or might have been, and there is no reply.
    private func lost(_ error: any Error, _ effect: Effect) -> any Error {
        let interruption = running?.interruption
        switch effect {
        case .harmless, .counted: return interruption ?? error
        case .read:
            if let interruption { return interruption }
            if case .protocolViolation? = error as? DBError { return error }
            return DBError.outcomeUnknown("The connection was lost before the server answered. \(error.localizedDescription)")
        case .write:
            if interruption != nil {
                return DBError.outcomeUnknown("The statement was stopped, but the server did not confirm it. Check whether it had any effect.")
            }
            return DBError.outcomeUnknown("The statement may have run: there was no valid answer. \(error.localizedDescription)")
        case .commit: return DBError.outcomeUnknown("The changes may have been saved: there was no valid answer. \(error.localizedDescription)")
        }
    }

    /// Secondaries refuse reads without a preference, and routers use it to choose a member.
    private func readPreference(for command: MongoDocument) -> MongoDocument? {
        var preference = dialer.options.readPreference
        switch connection.server.role {
        case .standalone, .primary: return nil
        // Writes go to the primaries whatever it says, and a transaction refuses it.
        case .router: return preference.mode != .primary && ReadOnlyGuard.violation(in: command) == nil ? preference.document : nil
        case .secondary, .other:
            if preference.mode == .primary { preference.mode = .primaryPreferred }
            return preference.document
        }
    }

    // MARK: Connecting again

    private func prepareConnection() async throws {
        guard !isClosed else { throw DBError.connection("The connection is closed.") }
        if connection.socket.isOpen, lastUse.duration(to: .now) > Self.trustedIdleTime {
            let socket = connection.socket
            _ = try? await withTimeout(Self.testTimeout, "") { try await socket.run(["ping": 1]) }
            lastUse = .now
        }
        // A router finds the new primary by itself.
        let isMisplaced = primaryMoved && dialer.canFollowPrimary && connection.server.replicaSet != nil
        guard !connection.socket.isOpen || isMisplaced else { return }
        guard case .interactive = purpose else { throw DBError.connection("The server closed the connection.") }

        let opening = Task { [dialer, connection, purpose] in
            try await dialer.reopen(after: connection.server, purpose: purpose)
        }
        running?.opening = opening
        defer { running?.opening = nil }
        do {
            let (newDialer, newConnection) = try await opening.value
            connection.socket.close()
            (dialer, connection, primaryMoved, lastUse) = (newDialer, newConnection, false, .now)
            if isClosed { newConnection.socket.close() }
        } catch {
            throw running?.interruption ?? error
        }
    }

    // MARK: Turns

    private func takeTurn() async throws {
        guard isBusy else { isBusy = true; return }
        lastID += 1
        let id = lastID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: DBError.cancelled)
                } else {
                    waiting.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.leaveQueue(id) }
        }
    }

    private func leaveQueue(_ id: Int) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: DBError.cancelled)
    }

    private func passTurn() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().continuation.resume() }
    }
}

private extension MongoDialer {
    /// Behind a tunnel, other members cannot be reached from here.
    var canFollowPrimary: Bool { config.ssh == nil && !options.isDirect }

    /// The primary of a replica set may be another server by now.
    func reopen(after server: ServerDescription, purpose: SessionPurpose) async throws -> (MongoDialer, MongoConnection) {
        guard canFollowPrimary, server.replicaSet != nil else { return (self, try await open()) }
        var known = config
        known.hosts = [endpoint] + (config.usesSRV ? [] : config.hosts) + server.members
        let host = try await MongoTopology.selectServer(for: known, purpose: purpose, connectTimeout: connectTimeout)
        guard host != endpoint else { return (self, try await open()) }
        let dialer = try MongoDialer(config: config, endpoint: host, tlsServerName: host.host, connectTimeout: connectTimeout)
        return (dialer, try await dialer.open())
    }

    /// Finds what a connection is doing and stops it, from another connection (ENG-3).
    /// - Returns: False when the server gives no way to do it.
    func stopWork(of connection: MongoConnection) async throws -> Bool {
        guard let id = connection.server.connectionID else { return false }
        let helper = try await open()
        defer { helper.socket.close() }
        // Behind a load balancer it could be another server, where the same number is somebody else.
        guard helper.server.processID == connection.server.processID else { return false }
        // https://www.mongodb.com/docs/manual/reference/operator/aggregation/currentOp/
        let scope: MongoDocument = helper.server.role == .router ? ["localOps": true] : [:]
        let reply = try await helper.socket.run([
            "aggregate": 1, "pipeline": [["$currentOp": .document(scope)], ["$match": ["connectionId": .int64(id)]]], "cursor": [:],
        ])
        let operations = (reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue ?? []).compactMap { $0.documentValue?["opid"] }
        for operation in operations { _ = try await helper.socket.run(["killOp": 1, "op": operation]) }
        return !operations.isEmpty
    }
}
