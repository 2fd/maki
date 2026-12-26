import DBCore
import DBPolicy
import Foundation
import Synchronization

/// Attends the requests of agents: finds the connection, applies the policy, asks the user unless the connection allows it, and only then runs
/// (SPEC section 5).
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
    private let estimates: EstimateDesk
    private let guarantees = KnownGuarantees()
    private let transfers: TransferDesk
    private let audit: any AuditSink
    private let prompts = PromptQueue()
    private let running = Mutex<[UUID: Running]>([:])
    private let standing: StandingApprovals

    /// - Parameter copies: for the files of the restores (DMP-6).
    public convenience init(connections: any ConnectionDirectory, policies: any AgentPolicyProviding, authority: any ApprovalAuthority, lock: any AppLockGate,
                            sessions: any SessionProviding, dumps: any DumpProviding, copies: PrivateCopies, audit: any AuditSink) {
        self.init(connections: connections, policies: policies, authority: authority, lock: lock, sessions: sessions, transfers: TransferDesk(dumps: dumps, copies: copies), audit: audit)
    }

    init(connections: any ConnectionDirectory, policies: any AgentPolicyProviding, authority: any ApprovalAuthority, lock: any AppLockGate,
         sessions: any SessionProviding, transfers: TransferDesk, audit: any AuditSink, standing: StandingApprovals = StandingApprovals()) {
        self.connections = connections
        self.policies = policies
        self.authority = authority
        self.lock = lock
        self.sessions = sessions
        estimates = EstimateDesk(sessions: sessions)
        self.transfers = transfers
        self.audit = audit
        self.standing = standing
    }

    /// Requests that wait for the user, including the one on screen: the current number and every change (APR-7).
    public func pendingRequests() async -> AsyncStream<Int> { await prompts.counts() }

    /// Denies everything that waits for the user. Call it for "Deny all" (`.deniedByUser`), when the user pauses agent access
    /// (`.agentAccessPaused`), and when the app locks (`.appLocked`, LOCK-6). Requests that wait for the app to be unlocked
    /// keep waiting in the last case. Statements already approved go on. A pause also ends the approvals for a while (APR-9).
    public func denyPending(_ reason: DenialReason) async {
        if reason == .agentAccessPaused { standing.endAll() }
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

    /// What the user approved for a while and still counts (APR-9), the newest first.
    public func standingApprovals() -> [StandingApproval] { standing.all }
    /// What already runs goes on.
    public func endStandingApproval(_ id: StandingApproval.ID) { standing.end(id) }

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
                    AgentConnection(alias: $0.alias, name: $0.name, engine: $0.engine, service: $0.serviceKind, environment: $0.environment, access: $0.agentAccess)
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
            if error.isAlarm {
                // Not in this task, which may be cancelled already.
                await Task { [policies, alarm = AgentAlarm(.readChangedDatabase, connectionName: trail.record.connectionName, requestID: trail.record.id)] in await policies.pause(because: alarm) }.value
                refusal.error.reasons.append("The CLI mode is paused now, until the user turns it on again.")
            }
            // The server read a text that the requester did not write (RO-9), so a place in it would be another one in theirs.
            if case .query(let asked) = job.operation, case .query(let sent) = trail.record.operation, asked != sent { refusal.error.server?.position = nil }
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
        let policy = await policies.currentPolicy()
        let scope = StandingApprovals.Scope(peer, on: connection, database: job.database ?? connection.database, trail.record.operation)
        var request: ApprovalRequest, plan: RequestPlan, isCovered: Bool
        repeat {
            // Without asking, it may need a session that can only read (MODE-4), and then the statement is another one. So this is done again when the
            // answer to another request that waited covers this one too.
            (request, plan, isCovered) = try await prepare(job, with: file, on: connection, level: scope.flatMap(standing.level), policy, &trail.record, from: peer, progress)
        } while try await waitsAgain(request, isCovered: isCovered, policy, &trail, progress)
        if !request.needsApproval {
            (trail.record.wasAllowed, trail.record.wasApprovedBefore) = (true, connection.agentAccess[request.assessment.action] == .ask)
            await authority.willRunWithoutAsking(request)
        }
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

    /// Asks the user if it has to. Returns true if they answered another request, and that answer covers this one.
    private func waitsAgain(_ request: ApprovalRequest, isCovered: Bool, _ policy: AgentPolicy, _ trail: inout Trail, _ progress: @escaping Progress) async throws(Refusal) -> Bool {
        guard request.needsApproval else { return false }
        return try await askForApproval(of: request, isCovered: isCovered, policy, &trail, progress) == .givenBefore
    }

    /// Everything that is known before asking the user.
    /// - Parameter level: what the user approved for a while. It is as if the connection allowed it, with the same rules (MODE-4, MODE-6). If it cannot run
    ///   like that, because nobody reads it first, the user can still approve it alone.
    /// - Returns: also whether that approval counts for this request.
    private func prepare(_ job: AgentJob, with file: RequestFile?, on connection: ConnectionConfig, level: AgentAction?, _ policy: AgentPolicy, _ record: inout AuditRecord,
                         from peer: PeerIdentity, _ progress: @escaping Progress) async throws(Refusal) -> (ApprovalRequest, RequestPlan, isCovered: Bool) {
        guard let level else {
            let (request, plan) = try await prepare(job, with: file, on: connection, access: connection.agentAccess, policy, &record, from: peer, progress)
            return (request, plan, true)
        }
        let before = record
        do throws(Refusal) {
            let (request, plan) = try await prepare(job, with: file, on: connection, access: connection.agentAccess.approved(upTo: level), policy, &record, from: peer, progress)
            return (request, plan, true)
        } catch {
            guard case .blocked = error.outcome else { throw error }
            record = before
            let (request, plan) = try await prepare(job, with: file, on: connection, access: connection.agentAccess, policy, &record, from: peer, progress)
            return (request, plan, false)
        }
    }

    private func prepare(_ job: AgentJob, with file: RequestFile?, on connection: ConnectionConfig, access: AgentAccess, _ policy: AgentPolicy, _ record: inout AuditRecord,
                         from peer: PeerIdentity, _ progress: @escaping Progress) async throws(Refusal) -> (ApprovalRequest, RequestPlan) {
        var effective = connection
        effective.agentAccess = access
        let plan = try await plan(job, with: file, on: effective, policy, &record, progress)
        record.database = plan.database
        let marked = try await marked(connection)
        let request = ApprovalRequest(id: record.id, receivedAt: record.date, expiresAt: Date().addingTimeInterval(Self.approvalLimit(policy) / .seconds(1)), peer: peer,
                                      connection: marked, database: plan.database, operation: record.operation,
                                      access: access, assessment: plan.assessment, reason: record.reason,
                                      rowLimit: min(job.rowLimit, max(1, policy.maximumRows)), estimate: plan.estimate, guarantee: plan.guarantee, transaction: plan.transaction,
                                      comments: record.comments)
        return (request, plan)
    }

    private enum Approval: Sendable, Equatable {
        /// Exactly this request.
        case given(ApprovalDuration, upTo: AgentAction)
        /// The answer to another request that waited covers this one too.
        case givenBefore
    }

    /// - Parameter isCovered: whether what the user approved for a while counts for it.
    private func askForApproval(of request: ApprovalRequest, isCovered: Bool, _ policy: AgentPolicy, _ trail: inout Trail, _ progress: @escaping Progress) async throws(Refusal) -> Approval {
        let limit = Self.approvalLimit(policy), scope = StandingApprovals.Scope(request), turn = standing.turn
        let needed = request.assessment.action, answer = Mutex<Approval>(.given(.once, upTo: needed))
        try await Self.report(.waitingForApproval, limit, progress)
        let denial = await prompts.ask(.approval, limit: limit, capacity: policy.maximumQueueLength) { [self] in
            // The request may have waited behind others: asking about something that cannot run any more is useless, and a
            // locked app must not show it.
            if let reason = await reasonToStop(request) { return reason }
            if isCovered, let level = scope.flatMap(standing.level), level >= needed {
                answer.withLock { $0 = .givenBefore }
                return nil
            }
            switch await authority.requestApproval(for: request) {
            case .denied(let reason): return reason
            case .approved(let digest, let duration, let chosen):
                let level = chosen ?? needed
                guard digest == request.digest, request.durations.contains(duration), request.levels.contains(level), duration != .once || level == needed else { return .approvalMismatch }
                answer.withLock { $0 = .given(duration, upTo: level) }
                // Here, because the next question comes right after this one, and may not be needed any more. An answer that comes too late is dropped.
                if let scope, let requester = request.peer.anchor, !Task.isCancelled { standing.add(scope, upTo: level, for: requester, duration, in: turn) }
                return nil
            }
        }
        let approval = answer.withLock { $0 }
        if denial == nil, case .givenBefore = approval { return approval }
        trail.record.wasAnswered = [nil, .deniedByUser, .approvalMismatch].contains(denial)
        if let denial { throw .denied(denial) }
        if case .given(let duration, let level) = approval { (trail.record.approvedFor, trail.record.approvedUpTo) = (duration, level) }
        return approval
    }

    /// Everything that is checked without the user. It completes `record` with what the user will see.
    private func plan(_ job: AgentJob, with file: RequestFile?, on connection: ConnectionConfig, _ policy: AgentPolicy, _ record: inout AuditRecord,
                      _ progress: @escaping Progress) async throws(Refusal) -> RequestPlan {
        guard let use = job.operation.fileUse else {
            var plan = RequestPlan(database: job.database ?? connection.database, assessment: try RequestChecks.assess(job, on: connection))
            plan.transaction = try RequestChecks.transaction(of: job, plan.assessment, on: connection)
            record.transaction = plan.transaction
            if let rewritten = try RequestChecks.rewritten(job, plan.assessment, on: connection) { (record.operation, record.comments) = (.query(statement: rewritten.statement), rewritten.comments) }
            if case .query(let statement) = record.operation, EstimateDesk.isUseful(for: connection) {
                // It could not be asked anyway, and the service would hear about it.
                guard await prompts.count < policy.maximumQueueLength else { throw .denied(.queueFull) }
                try await Self.report(.estimating, EstimateDesk.wholeLimit, progress)
                let isReadOnly = connection.agentAccess.needsReadOnlySession(for: plan.assessment.action)
                let answer = try await estimates.ask(about: statement, on: connection, isReadOnly: isReadOnly)
                if let estimate = answer.estimate {
                    (plan.estimate, record.usage) = (estimate, .init(estimate: estimate))
                    try EstimateRules.check(estimate, on: connection, isReadOnly: isReadOnly)
                    plan.assessment = plan.assessment.completed(with: estimate)
                    try RequestChecks.check(plan.assessment, on: connection)
                }
                guarantees.remember(answer.guarantee, of: connection.relevantToAgents)
            }
            if connection.agentAccess.needsReadOnlySession(for: plan.assessment.action) { plan.guarantee = guarantees.guarantee(of: connection.relevantToAgents) }
            return plan
        }
        guard let file else { throw .blocked(.malformedRequest, "The request has no open file.") }
        return switch use {
        case .toWrite: try await transfers.planDump(job, of: connection, to: file, &record.operation)
        case .toRead: try await transfers.planRestore(job, into: connection, from: file, &record.operation, progress)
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
                try await sessions.openSession(for: config, purpose: .agent(readOnly: request.isReadOnlySession))
            }
            trail.session = session
            if changesDatabase, let database = request.database {
                try await withDeadline(Self.connectionLimit - (.now - started)) { try await session.useDatabase(database) }
            }
        } catch { throw .connecting(error, hiding: ConnectionMask(request.connection)).noticing(error) }
        try await checkTerms(of: request, with: session, timeout, &trail, progress)

        // Connecting may take a while. This is the last moment to stop.
        if let reason = await reasonToStop(request) { throw .denied(reason) }
        try await Self.report(.running, timeout + Self.statementGrace, progress)
        let results: [ResultSet]
        do {
            results = try await withDeadline(timeout + Self.statementGrace) {
                switch request.operation {
                case .query(let statement):
                    try await session.execute(statement, options: ExecuteOptions(rowLimit: request.rowLimit, timeout: timeout, isAtomic: request.savesTogether))
                case .schema(let object):
                    try await withDeadline(timeout) { try await SchemaReader.read(object, from: session) }
                case .dump, .restore:
                    throw DBError.unsupported("It is not a statement.")
                }
            }
        } catch { throw .running(error, of: request, timeout: timeout, isStopped: stop.isSet).noticing(error) }
        let (rowsRead, bytesRead, bytesBilled) = (results.total(of: \.rowsRead), results.total(of: \.bytesRead), results.total(of: \.bytesBilled))
        if rowsRead != nil || bytesRead != nil || bytesBilled != nil {
            trail.record.usage = .init(estimate: request.estimate, rowsRead: rowsRead, bytesRead: bytesRead, bytesBilled: bytesBilled)
        }
        // The server was faster than the user, who does not want the requester to have these rows.
        if stop.isSet, request.assessment.isAllowedReadOnly { throw .stopped("statement") }
        let bytes = await policies.currentPolicy().maximumResponseBytes
        return ResultTrimmer.trim(results, rowLimit: request.rowLimit,
                                  byteLimit: min(max(bytes, Self.responseBytes.lowerBound), Self.responseBytes.upperBound))
    }

    /// What the user was told has to be true when it runs, and not only when the user read it (BQ-2, D14).
    private func checkTerms(of request: ApprovalRequest, with session: any DatabaseSession, _ timeout: Duration, _ trail: inout Trail,
                            _ progress: @escaping Progress) async throws(Refusal) {
        if request.isReadOnlySession {
            let guarantee = await session.readOnlyGuarantee
            guarantees.remember(guarantee, of: request.connection.relevantToAgents)
            if request.guarantee?.isByServer == true, !guarantee.isByServer { throw .denied(.termsChanged) }
        }
        guard let approved = request.estimate, case .query(let statement) = request.operation else { return }
        try await Self.report(.estimating, EstimateDesk.answerLimit, progress)
        let now: QueryEstimate?
        do { now = try await EstimateDesk.estimate(statement, with: session) } catch {
            // Nothing ran, but the user approved to send it, and this is what would come back.
            throw Refusal.isAnswer(error) && !Task.isCancelled ? .running(error, of: request, timeout: timeout, isStopped: false) : .connecting(error, hiding: ConnectionMask(request.connection))
        }
        guard let now, EstimateRules.stillHolds(approved, given: now) else {
            if let now { trail.record.usage = .init(estimate: now) }
            throw .denied(.termsChanged)
        }
    }

    // MARK: Checks

    /// A file that agents cannot use is refused before the user is asked, and the approval is for the one that is there now.
    private func marked(_ connection: ConnectionConfig) async throws(Refusal) -> ConnectionConfig {
        do { return try await withDeadline(Self.connectionLimit) { [sessions] in try await sessions.marked(connection) } } catch {
            throw .connecting(error, hiding: ConnectionMask(connection))
        }
    }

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
        guard let current, !request.connection.agentAccess.exceeds(current.agentAccess),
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
            If it exists, the user can turn on its CLI mode in \(AppIdentity.appName).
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

private extension [ResultSet] {
    /// `nil` when the service does not say it.
    func total<Number: FixedWidthInteger>(of amount: (ResultSet) -> Number?) -> Number? {
        let counts = compactMap(amount)
        return counts.isEmpty ? nil : counts.reduce(0) { sum, count in
            let (sum, isTooLarge) = sum.addingReportingOverflow(Swift.max(count, 0))
            return isTooLarge ? .max : sum
        }
    }
}

extension ConnectionConfig {
    /// Everything that the user saw or that decides where the statement goes. What only matters inside the app is left out, and
    /// so are the access, which is compared apart, and the mark of a file, which only a request has.
    var relevantToAgents: ConnectionConfig {
        var copy = withoutFileMark
        copy.color = .gray
        copy.group = nil
        copy.safeMode = .off
        copy.agentAccess = .off
        copy.approvalDuration = nil
        return copy
    }
}
