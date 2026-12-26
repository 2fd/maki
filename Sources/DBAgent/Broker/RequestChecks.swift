import DBCore
import DBPolicy

/// A request that passed every check that does not need the user.
struct RequestPlan: Sendable {
    /// The one that the session will use.
    var database: String?
    var assessment: StatementAssessment
    /// See `ApprovalRequest`.
    var estimate: QueryEstimate?
    var guarantee: ReadOnlyGuarantee?
    var transaction: TransactionUse?
    /// `nil` for a statement.
    var transfer: TransferDesk.Work?
}

/// What can be told from a request and its connection alone, before asking the user.
enum RequestChecks {
    private static let maximumName = 512
    /// Whoever approves has to read them.
    private static let maximumObjects = 1_000

    /// What the log says when the request ends before the app knows more about it.
    static func operation(of job: AgentJob, with file: RequestFile?) -> AgentOperation {
        switch job.operation {
        case .query(let statement): .query(statement: statement)
        case .schema(let object): .schema(object: object)
        case .dump: .dump(nil, path: file?.path ?? "")
        case .restore(let options): .restore(RestoreSource(path: file?.path ?? "", size: file?.size ?? 0), options: options)
        }
    }

    static func problem(with job: AgentJob) -> String? {
        if case .query(let statement) = job.operation, statement.allSatisfy(\.isWhitespace) { return "The statement is empty." }
        if job.rowLimit < 1 { return "The row limit must be at least 1." }
        if let timeout = job.timeout, timeout <= .zero { return "The timeout must be more than zero." }
        if let database = job.database, let problem = problem(withName: database) { return "The database name \(problem)" }
        if !job.usesTransaction { guard case .query = job.operation else { return "Only a query can go without a transaction." } }
        if case .schema(let object?) = job.operation, let problem = problem(withName: object) { return "The object name \(problem)" }
        if case .dump(_, let objects?, _) = job.operation {
            if objects.isEmpty { return "The list of objects is empty." }
            if objects.count > maximumObjects { return "A dump can have at most \(maximumObjects) objects, or the whole database." }
            for object in objects { if let problem = problem(withName: object) { return "The name of an object \(problem)" } }
        }
        return nil
    }

    private static func problem(withName name: String) -> String? {
        if name.isEmpty { return "is empty." }
        if name.utf8.count > maximumName { return "is too long." }
        return UntrustedText.hasHiddenCharacters(name) ? "has invisible characters." : nil
    }

    /// Why `--database` says nothing about this connection.
    static func hint(aboutDatabasesOf connection: ConnectionConfig) -> String {
        let name = connection.serviceKind.displayName
        return connection.engine == .bigquery ? "In \(name), write the dataset before the name of the table." : "\(name) has a single database."
    }

    /// For the requests without a file.
    static func assess(_ job: AgentJob, on connection: ConnectionConfig) throws(Refusal) -> StatementAssessment {
        if job.database != nil, !connection.hasDatabases { throw .blocked(.unsupported, hint(aboutDatabasesOf: connection)) }
        switch job.operation {
        case .dump, .restore: throw .blocked(.malformedRequest, "The request has no open file.")
        case .schema(let object):
            guard !connection.engine.isKeyValue else {
                throw .blocked(.unsupported, "\(connection.engine.displayName) has keys, not tables. Use “\(AppIdentity.cliName) query”.")
            }
            if let object { _ = try reference(to: object, engine: connection.engine) }
            return StatementAssessment(kind: .read, statementCount: 1)
        case .query(let statement):
            // First of all, so that it never depends on what the statement is (TX-2).
            if !job.usesTransaction, !connection.agentAccess.canChange {
                throw .blocked(.blockedByPolicy, "“--no-transaction” needs permission to update, and agents can only read from this connection. The statement was not run.")
            }
            let assessment = StatementPolicy.assess(statement, engine: connection.engine)
            // Before the access, which has nothing to do with it: the agent learns what to correct, and the user is not asked in vain.
            if case .syntax(let message, let position)? = assessment.syntaxError { throw .unreadable(message, at: position) }
            guard assessment.statementCount > 0 else { throw .blocked(.malformedRequest, "There is no statement to run.") }
            try check(assessment, on: connection)
            return assessment
        }
    }

    /// Refuses what the CLI mode of the connection denies (D4).
    static func check(_ assessment: StatementAssessment, on connection: ConnectionConfig) throws(Refusal) {
        let access = connection.agentAccess
        guard access[assessment.action] == .deny else { return }
        guard access.canChange else { throw notARead(assessment.readOnlyViolations.isEmpty ? ["It is not a read."] : assessment.readOnlyViolations) }
        // The warnings also have what is only a doubt, such as a function that nobody knows.
        let reasons = assessment.readOnlyViolations + assessment.warnings.filter { $0.severity != .info }.map(\.message).filter { !assessment.readOnlyViolations.contains($0) }
        throw .blocked(.blockedByPolicy, "Agents cannot delete in this connection, and this statement can do it. It was not run.", reasons: reasons)
    }

    static func notARead(_ reasons: [String]) -> Refusal {
        .blocked(.blockedByPolicy, "Agents can only read from this connection, and this statement was not run.", reasons: reasons)
    }

    /// How a statement that passed the other checks will run, for the user to see it (TX-1, TX-3).
    static func transaction(of job: AgentJob, _ assessment: StatementAssessment, on connection: ConnectionConfig) throws(Refusal) -> TransactionUse? {
        guard case .query(let statement) = job.operation else { return nil }
        guard connection.serviceKind.hasTransactions else { return assessment.isAllowedReadOnly ? nil : .unavailable }
        // A session that only reads undoes its transaction. D1 has none to undo.
        guard !connection.agentAccess.needsReadOnlySession(for: assessment.action) else { return connection.serviceKind == .d1 ? nil : .inside }
        guard job.usesTransaction else { return .declined }
        if let obstacle = TransactionPolicy.obstacle(in: statement, engine: connection.engine) {
            throw .blocked(.unsupported, "The statement cannot run in a transaction. It was not run, and the user was not asked.", reasons: [
                obstacle, "With “--no-transaction” each statement is saved when it ends, and the user sees it in red.",
            ])
        }
        return .inside
    }

    private static let maximumComment = 500, maximumComments = 10

    /// What runs instead of the statement in a session that only reads, already checked, and its comments (RO-9). `nil` if it runs as it is.
    static func rewritten(_ job: AgentJob, _ assessment: StatementAssessment, on connection: ConnectionConfig) throws(Refusal) -> (statement: String, comments: String?)? {
        guard case .query(let statement) = job.operation, connection.agentAccess.needsReadOnlySession(for: assessment.action), ReadRewriter.applies(to: connection.engine) else { return nil }
        let written: String
        do { written = try ReadRewriter.rewritten(statement, engine: connection.engine) } catch {
            let app = AppIdentity.appName
            switch error {
            // Most of the time it is a mistake, which the agent can correct.
            case .unreadable(let reason):
                let message = "\(app) could not read this statement, so it does not know that it only reads. It was not run.", reason = UntrustedText.singleLine(reason, limit: 300)
                throw Refusal(error: AgentError(.syntaxError, message, reasons: [reason, "If it is right for the server, write it in a simpler way."]), outcome: .blocked(reasons: [message, reason]))
            case .notARead(let reason): throw notARead([reason])
            case .unstable(let piece):
                let subject = piece.map { "“\($0)”" } ?? "a part of it"
                throw .blocked(.unsupported, "\(app) writes each query again before it runs, and could not do it with \(subject) without a change. It was not run. Write that in another way.")
            }
        }
        // The other reader said that the first text was fine. This is the one that the server gets.
        let assessment = StatementPolicy.assess(written, engine: connection.engine)
        guard assessment.isAllowedReadOnly else { throw notARead(assessment.readOnlyViolations) }
        let all = ReadRewriter.comments(in: statement, engine: connection.engine).map { UntrustedText.singleLine($0, limit: maximumComment) }.filter { !$0.isEmpty }
        let shown = all.prefix(maximumComments) + (all.count > maximumComments ? ["… and \(all.count - maximumComments) more"] : [])
        return (written, shown.isEmpty ? nil : shown.joined(separator: "\n"))
    }

    static func reference(to object: String, engine: Engine) throws(Refusal) -> ObjectRef {
        do { return try SchemaReader.reference(to: object, engine: engine) } catch { throw .blocked(.malformedRequest, error.localizedDescription) }
    }
}

extension ApprovalRequest {
    /// A session that only reads has a transaction of its own, which it always undoes.
    var savesTogether: Bool { !isReadOnlySession && transaction?.isInside == true }
}
