import DBCore
import DBPolicy
import Foundation
import Synchronization

/// Attends the requests of agents: finds the connection, applies the policy, asks the user and only then runs (SPEC section 5).
///
/// Cancelling the task that called `handle` means that the requester left: it takes back the question to the user, or stops
/// the statement.
public final class AgentBroker: Sendable {
    /// `limit` is the longest time until the next step or the reply. Throwing means that the requester left.
    typealias Progress = @Sendable (AgentProgress, _ limit: Duration) async throws -> Void

    /// SSH tunnel, login and change of database.
    private static let connectionLimit = Duration.seconds(60)
    /// The drivers stop the statement by themselves. This is for one that does not.
    private static let statementGrace = Duration.seconds(15)
    private static let responseBytes = 16 * 1024...FrameChannel.maximumFrame - 64 * 1024
    private static let maximumReason = 500
    private static let maximumShownName = 80

    private let connections: any ConnectionDirectory
    private let policies: any AgentPolicyProviding
    private let authority: any ApprovalAuthority
    private let lock: any AppLockGate
    private let sessions: any SessionProviding
    private let transfers: TransferDesk
    private let audit: any AuditSink
    private let prompts = PromptQueue()
    private let running = Mutex<[UUID: Running]>([:])

    /// - Parameter copies: for the files of the restores (DMP-6).
    public convenience init(connections: any ConnectionDirectory, policies: any AgentPolicyProviding, authority: any ApprovalAuthority, lock: any AppLockGate,
                            sessions: any SessionProviding, dumps: any DumpProviding, copies: PrivateCopies, audit: any AuditSink) {
        self.init(connections: connections, policies: policies, authority: authority, lock: lock, sessions: sessions, transfers: TransferDesk(dumps: dumps, copies: copies), audit: audit)
    }

    init(connections: any ConnectionDirectory, policies: any AgentPolicyProviding, authority: any ApprovalAuthority, lock: any AppLockGate,
         sessions: any SessionProviding, transfers: TransferDesk, audit: any AuditSink) {
        self.connections = connections
        self.policies = policies
        self.authority = authority
        self.lock = lock
        self.sessions = sessions
        self.transfers = transfers
        self.audit = audit
    }

    /// Requests that wait for the user, including the one on screen: the current number and every change (APR-7).
    public func pendingRequests() async -> AsyncStream<Int> { await prompts.counts() }

    /// Denies everything that waits for the user. Call it for "Deny all" (`.deniedByUser`), when the user pauses agent access
    /// (`.agentAccessPaused`), and when the app locks (`.appLocked`, LOCK-6). Requests that wait for the app to be unlocked
    /// keep waiting in the last case. Statements already approved go on.
    public func denyPending(_ reason: DenialReason) async {
        await prompts.denyAll(reason == .appLocked ? .approval : nil, reason: reason)
    }

    /// Stops a request that the user approved, also a statement, and the requester hears that the user did it (DMP-11). One that still
    /// waits for the user is denied. After the end of the request it does nothing.
    /// - Parameter id: of its `ApprovalRequest` and its `AuditRecord`.
    public func cancel(_ id: UUID) {
        guard let request = running.withLock({ $0[id] }) else { return }
        request.stop.set()
        request.task.cancel()
    }

    /// What a crash left on the disk. Nothing may run yet.
    func removeLeftovers() { transfers.copies.removeLeftovers() }

    /// - Parameter file: only for a dump or a restore.
    func handle(_ request: AgentRequest, with file: RequestFile? = nil, from peer: PeerIdentity, progress: @escaping Progress) async throws(AgentError) -> AgentReply {
        switch request {
        case .status:
            return .status(AgentStatus(version: AppIdentity.version, isLocked: await lock.isLocked(), isPaused: await policies.currentPolicy().isPaused,
                                       pendingRequests: await prompts.count))
        case .connections:
            do throws(Refusal) {
                try await admit(peer, progress)
                let visible = try await visibleConnections().sorted { $0.alias < $1.alias }
                return .connections(visible.map {
                    AgentConnection(alias: $0.alias, name: $0.name, engine: $0.engine, environment: $0.environment, access: $0.agentAccess)
                })
            } catch { throw error.error }
        case .run(let job):
            return try await run(job, with: file, from: peer, progress)
        }
    }

    // MARK: Pipeline

    /// What a request leaves behind, however it ends.
    private struct Trail: Sendable {
        var record: AuditRecord
        var session: (any DatabaseSession)?
    }

    private typealias Ending = (trail: Trail, reply: Result<AgentReply, Refusal>)

    /// A request that did not end, for `cancel`.
    private struct Running {
        let task: Task<Ending, Never>
        let stop: StopMark
    }

    private func run(_ job: AgentJob, with file: RequestFile?, from peer: PeerIdentity, _ progress: @escaping Progress) async throws(AgentError) -> AgentReply {
        let reason = UntrustedText.singleLine(job.reason ?? "", limit: Self.maximumReason), id = UUID(), stop = StopMark()
        let start = Trail(record: AuditRecord(id: id, date: Date(), peer: peer, connectionID: nil,
                                              connectionName: UntrustedText.name(job.connection, limit: Self.maximumShownName) ?? "Unknown connection",
                                              operation: RequestChecks.operation(of: job, with: file), reason: reason.isEmpty ? nil : reason, outcome: .succeeded(rows: 0), duration: nil,
                                              wasAnswered: false))
        // `cancel` has to stop the request and not the client, which waits for the answer. It can come as soon as the task starts.
        let task = running.withLock { running in
            let task = Task { await follow(job, with: file, from: peer, start, stop, progress) }
            running[id] = Running(task: task, stop: stop)
            return task
        }
        let (trail, ending) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        running.withLock { $0[id] = nil }
        // A task of its own, so that a requester that left cannot stop the log or leave a session open.
        await Task { [audit] in
            await audit.record(trail.record)
            await trail.session?.close()
        }.value
        do { return try ending.get() } catch { throw error.error }
    }

    private func follow(_ job: AgentJob, with file: RequestFile?, from peer: PeerIdentity, _ start: Trail, _ stop: StopMark, _ progress: @escaping Progress) async -> Ending {
        var trail = start
        do throws(Refusal) {
            let reply = try await attempt(job, with: file, from: peer, &trail, stop, progress)
            if case .transfer(let transfer) = reply { trail.record.transfer = transfer }
            trail.record.outcome = .succeeded(rows: reply.rowCount)
            return (trail, .success(reply))
        } catch {
            var refusal = error
            if stop.isSet, refusal.outcome == .denied(.requesterDisconnected) {
                // Nothing was sent yet. Without an approval, it is one more way to deny it.
                let wasApproved = trail.record.outcome == .running
                refusal = wasApproved ? .stopped(job.operation.noun, " before it ran") : .denied(.deniedByUser)
                trail.record.wasAnswered = true
            }
            (trail.record.outcome, trail.record.stop) = (refusal.outcome, refusal.stop)
            return (trail, .failure(refusal))
        }
    }

    private func attempt(_ job: AgentJob, with file: RequestFile?, from peer: PeerIdentity, _ trail: inout Trail, _ stop: StopMark,
                         _ progress: @escaping Progress) async throws(Refusal) -> AgentReply {
        if let problem = RequestChecks.problem(with: job) { throw .blocked(.malformedRequest, problem) }
        try await admit(peer, progress)
        let connection = try await connection(named: job.connection)
        trail.record.connectionID = connection.id
        trail.record.connectionName = connection.name
        let plan = try await plan(job, with: file, on: connection, &trail.record.operation, progress)
        trail.record.database = plan.database

        let policy = await policies.currentPolicy()
        let limit = Self.approvalLimit(policy), now = Date()
        let request = ApprovalRequest(id: trail.record.id, receivedAt: trail.record.date, expiresAt: now.addingTimeInterval(limit / .seconds(1)), peer: peer,
                                      connection: connection, database: plan.database, operation: trail.record.operation,
                                      access: connection.agentAccess, assessment: plan.assessment, reason: trail.record.reason,
                                      rowLimit: min(job.rowLimit, max(1, policy.maximumRows)))
        try await Self.report(.waitingForApproval, limit, progress)
        let denial = await prompts.ask(.approval, limit: limit, capacity: policy.maximumQueueLength) { [self] in
            // The request may have waited behind others: asking about something that cannot run any more is useless, and a
            // locked app must not show it.
            if let reason = await reasonToStop(request) { return reason }
            return switch await authority.requestApproval(for: request) {
            case .denied(let reason): reason
            case .approved(let digest): digest == request.digest ? nil : .approvalMismatch
            }
        }
        trail.record.wasAnswered = [nil, .deniedByUser, .approvalMismatch].contains(denial)
        if let denial { throw .denied(denial) }
        // Before anything is sent, so that the log has it even if the app crashes.
        trail.record.outcome = .running
        await audit.record(trail.record)
        guard let work = plan.transfer else {
            return .result(try await execute(request, timeout: min(job.timeout ?? AgentJob.defaultTimeout, AgentJob.maximumTimeout), &trail, stop, progress))
        }
        if let reason = await reasonToStop(request) { throw .denied(reason) }
        let started = ContinuousClock.now
        defer { trail.record.duration = (ContinuousClock.now - started) / .seconds(1) }
        return .transfer(try await transfers.run(request, work, timeout: job.timeout.map { min($0, AgentJob.maximumTransferTimeout) }, stop, progress))
    }

    /// Everything that is checked without the user. It completes `operation` with what the user will see.
    private func plan(_ job: AgentJob, with file: RequestFile?, on connection: ConnectionConfig, _ operation: inout AgentOperation,
                      _ progress: @escaping Progress) async throws(Refusal) -> RequestPlan {
        guard let use = job.operation.fileUse else {
            return RequestPlan(database: job.database ?? connection.database, assessment: try RequestChecks.assess(job, on: connection))
        }
        guard let file else { throw .blocked(.malformedRequest, "The request has no open file.") }
        return switch use {
        case .toWrite: try await transfers.planDump(job, of: connection, to: file, &operation)
        case .toRead: try await transfers.planRestore(job, into: connection, from: file, &operation, progress)
        }
    }

    /// The approved request, and nothing else, decides what runs here.
    private func execute(_ request: ApprovalRequest, timeout: Duration, _ trail: inout Trail, _ stop: StopMark,
                         _ progress: @escaping Progress) async throws(Refusal) -> AgentResult {
        if let reason = await reasonToStop(request) { throw .denied(reason) }
        try await Self.report(.connecting, Self.connectionLimit, progress)
        let started = ContinuousClock.now
        defer { trail.record.duration = (ContinuousClock.now - started) / .seconds(1) }

        var config = request.connection
        // MongoDB looks for the user in the database of the connection, so another one has to wait until after the login.
        let changesDatabase = config.engine == .mongodb && request.database != config.database
        if !changesDatabase { config.database = request.database }
        let session: any DatabaseSession
        do {
            session = try await withDeadline(Self.connectionLimit) { [sessions, config] in
                try await sessions.openSession(for: config, purpose: .agent(readOnly: request.access != .readWrite))
            }
            trail.session = session
            if changesDatabase, let database = request.database {
                try await withDeadline(Self.connectionLimit - (.now - started)) { try await session.useDatabase(database) }
            }
        } catch { throw .connecting(error, hiding: ConnectionMask(request.connection)) }

        // Connecting may take a while. This is the last moment to stop.
        if let reason = await reasonToStop(request) { throw .denied(reason) }
        try await Self.report(.running, timeout + Self.statementGrace, progress)
        let results: [ResultSet]
        do {
            results = try await withDeadline(timeout + Self.statementGrace) {
                switch request.operation {
                case .query(let statement):
                    try await session.execute(statement, options: ExecuteOptions(rowLimit: request.rowLimit, timeout: timeout))
                case .schema(let object):
                    try await withDeadline(timeout) { try await SchemaReader.read(object, from: session) }
                case .dump, .restore:
                    throw DBError.unsupported("It is not a statement.")
                }
            }
        } catch {
            throw .running(error, of: request, timeout: timeout, isStopped: stop.isSet)
        }
        // The server was faster than the user, who does not want the requester to have these rows.
        if stop.isSet, request.assessment.isAllowedReadOnly { throw .stopped("statement") }
        let bytes = await policies.currentPolicy().maximumResponseBytes
        return ResultTrimmer.trim(results, rowLimit: request.rowLimit,
                                  byteLimit: min(max(bytes, Self.responseBytes.lowerBound), Self.responseBytes.upperBound))
    }

    // MARK: Checks

    /// Pause and lock, before anything about the connections is looked up (SEC-5, LOCK-5).
    private func admit(_ peer: PeerIdentity, _ progress: @escaping Progress) async throws(Refusal) {
        let policy = await policies.currentPolicy()
        guard !policy.isPaused else { throw .denied(.agentAccessPaused) }
        guard await lock.isLocked() else { return }
        let limit = Self.approvalLimit(policy)
        let expiresAt = Date().addingTimeInterval(limit / .seconds(1))
        try await Self.report(.waitingForUnlock, limit, progress)
        let denial = await prompts.ask(.unlock, limit: limit, capacity: policy.maximumQueueLength) { [lock] in
            await lock.requestUnlock(for: peer, expiresAt: expiresAt)
        }
        guard let denial else { return }
        // Refusing to unlock, or not answering, leaves the app locked (LOCK-5).
        let isAboutTheLock = ![.requesterDisconnected, .queueFull, .agentAccessPaused].contains(denial)
        throw .denied(isAboutTheLock ? .appLocked : denial)
    }

    /// Why an approved request cannot run, or `nil`. Asks everyone again, because the user may have changed anything
    /// while it waited (APR-8, LOCK-6).
    private func reasonToStop(_ request: ApprovalRequest) async -> DenialReason? {
        guard !Task.isCancelled else { return .requesterDisconnected }
        guard await !policies.currentPolicy().isPaused else { return .agentAccessPaused }
        let current = try? await connections.allConnections().first { $0.id == request.connection.id }
        guard let current, current.agentAccess.privilege >= request.access.privilege,
              current.relevantToAgents == request.connection.relevantToAgents else { return .connectionChanged }
        return await lock.isLocked() ? .appLocked : nil
    }

    private func visibleConnections() async throws(Refusal) -> [ConnectionConfig] {
        do { return try await connections.allConnections().filter { $0.agentAccess != .off } } catch {
            throw .failed(AgentError(.internalError, "\(AppIdentity.appName) could not read its connections."))
        }
    }

    /// Connections without agent access do not take part, so nothing here tells them apart from those that do not exist.
    private func connection(named name: String) async throws(Refusal) -> ConnectionConfig {
        let visible = try await visibleConnections()
        var matches = visible.filter { $0.alias == name }
        if matches.isEmpty { matches = visible.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        if matches.count == 1 { return matches[0] }
        guard matches.isEmpty else {
            let aliases = matches.map(\.alias).sorted().joined(separator: ", ")
            throw .blocked(.connectionNotFound, "“\(UntrustedText.singleLine(name, limit: Self.maximumShownName))” is the name of more than one connection. "
                + "Use the alias: \(aliases).")
        }
        // Agents sometimes give a connection string, with its password, and this message goes to the log (CON-9).
        let subject = UntrustedText.name(name, limit: Self.maximumShownName).map { "No connection named “\($0)”" } ?? "No connection with that name"
        throw .blocked(.connectionNotFound, """
            \(subject) is available to agents. “\(AppIdentity.cliName) connections” lists the ones that are. \
            If it exists, the user can turn on its agent access in \(AppIdentity.appName).
            """)
    }

    private static func approvalLimit(_ policy: AgentPolicy) -> Duration {
        policy.approvalTimeout.isFinite ? .seconds(min(max(policy.approvalTimeout, 0), 86_400)) : .seconds(AgentPolicy().approvalTimeout)
    }

    static func report(_ step: AgentProgress, _ limit: Duration, _ progress: Progress) async throws(Refusal) {
        do { try await progress(step, limit) } catch { throw .denied(.requesterDisconnected) }
        guard !Task.isCancelled else { throw .denied(.requesterDisconnected) }
    }
}

private extension AgentReply {
    /// For the log.
    var rowCount: Int? {
        switch self {
        case .status, .connections: nil
        case .result(let result): result.results.reduce(0) { $0 + ($1.columns.isEmpty ? $1.affectedRows ?? 0 : $1.rows.count) }
        case .transfer(let transfer): transfer.items
        }
    }
}

private extension ConnectionConfig {
    /// Everything that the user saw or that decides where the statement goes. What only matters inside the app is left out, and
    /// so is the access, which is compared by privilege.
    var relevantToAgents: ConnectionConfig {
        var copy = self
        copy.color = .gray
        copy.group = nil
        copy.safeMode = .off
        copy.agentAccess = .off
        return copy
    }
}
