import DBCore
import DBNet
import DBSQLite
import Foundation

/// A session with a server of libSQL. Between two calls there is nothing in the server, unless the user has a transaction open: a stream that
/// waits for ten seconds is lost.
actor LibSQLSession: RemoteSession {
    /// What the server knows.
    enum Dialect: Sendable {
        /// Hrana 3: streams with cursors, and the questions about a statement.
        case streams
        /// Only `/v2/pipeline`, and all that matters has to go in one request. `tursodb --sync-server` is such a server.
        case singleRequests
    }

    nonisolated let purpose: SessionPurpose
    nonisolated let server: HranaServer
    nonisolated let dialect: Dialect
    private nonisolated let isStandard: Bool
    let serverInfo: ServerInfo
    let readOnlyGuarantee: ReadOnlyGuarantee

    private nonisolated let line = CallLine()
    private var isClosed = false
    /// The transaction of the user.
    private var transaction: HranaStream?
    private var lostTransaction = false
    private var farewells: [Int: Task<Void, Never>] = [:]
    private var lastFarewell = 0
    /// See `RowGuard`.
    private var marks: [String: String] = [:]
    /// Tables where the server keeps its vector indexes.
    private var hidden: Set<String> = []
    var hiddenTables: Set<String> { hidden }

    /// How long the server can say nothing. macOS does not notice every connection that is lost.
    struct Patience: Sendable {
        /// While a statement works, if the caller has no limit of its own.
        var statement = Duration.seconds(3600)
        /// For the lists and the tables of the app.
        var own = Duration.seconds(300)
        /// For a part of a copy, which is short.
        var page = Duration.seconds(60)
    }
    nonisolated let patience: Patience

    static func connect(_ server: HranaServer, purpose: SessionPurpose, timeout: Duration, patience: Patience = Patience()) async throws -> LibSQLSession {
        let found = try await LibSQLAccess.connect(server, purpose: purpose, timeout: timeout)
        return LibSQLSession(server, purpose, found, patience)
    }

    private init(_ server: HranaServer, _ purpose: SessionPurpose, _ found: LibSQLAccess, _ patience: Patience) {
        (self.server, self.purpose, self.patience) = (server, purpose, patience)
        (dialect, serverInfo, readOnlyGuarantee, isStandard) = (found.dialect, found.info, found.guarantee, found.isStandard)
    }

    // MARK: State

    var isAlive: Bool { !isClosed }
    nonisolated func userAccess() async throws -> UserAccess? { try await LibSQLAccess.access(server, dialect, isStandard: isStandard) }
    func ping() async throws { _ = try await read(["SELECT 1"]) }
    nonisolated func cancel() async { line.cancel() }

    func close() async {
        isClosed = true
        line.cancel()
        if let transaction { bidFarewell(to: transaction) }
        transaction = nil
        for farewell in farewells.values { await farewell.value }
    }

    /// The server ends a stream by itself, but not at once, and each one is a connection less for others. Nobody has to wait for it.
    private func bidFarewell(to stream: HranaStream) {
        guard stream.isOpen else { return }
        lastFarewell += 1
        let id = lastFarewell
        farewells[id] = Task {
            await stream.close()
            farewells[id] = nil
        }
    }

    /// Runs `body` as the only call. A failure says what is known: `mayWrite` is for the calls whose outcome matters.
    private func perform<Value: Sendable>(_ body: @escaping @Sendable (isolated LibSQLSession) async throws -> Value) async throws -> Value {
        guard !isClosed else { throw DBError.connection("The session is closed.") }
        do { return try await line.run { try await body(self) } } catch let failure as HranaFailure { throw failure.error } catch { throw error.asDBError }
    }

    // MARK: Statements

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let statements = UserStatement.all(in: text)
        guard purpose.isReadOnly else {
            return try await perform { options.isAtomic ? try await $0.runAtomically(statements, options) : try await $0.run(statements, options) }
        }
        guard statements.count <= 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
        guard let statement = statements.first else { return [] }
        if let problem = statement.readOnlyProblem { throw DBError.unsupported("This session is read-only. \(problem)") }
        return try await perform { [try await $0.withLimit(options.timeout, mayWrite: false) { try await $0.runRead(statement, options) }] }
    }

    /// - Parameter mayWrite: After the limit, nobody knows if the statement ran.
    private func withLimit<Value: Sendable>(_ timeout: Duration?, mayWrite: Bool, _ body: @escaping @Sendable (isolated LibSQLSession) async throws -> Value) async throws -> Value {
        guard let timeout else { return try await body(self) }
        do {
            return try await withTimeout(min(timeout, patience.statement), "The statement took too long, and was stopped.") { try await body(self) }
        } catch DBError.timeout(let message) where mayWrite {
            throw DBError.outcomeUnknown("\(message) It is not known if the server made the change.")
        }
    }

    private var byteLimit: Int { isInteractive ? 512 << 20 : 64 << 20 }

    /// TUR-2. Nothing here depends on one check alone: the statement was checked by this app, the server says what it thinks of it inside of a
    /// transaction, and the same transaction is undone after it. Outside of one it does not run.
    private func runRead(_ statement: UserStatement, _ options: ExecuteOptions) async throws -> ResultSet {
        let start = ContinuousClock.now
        guard dialect == .streams else {
            let result = try await group([statement.text], statement: statement)[0]
            return Self.limited(result, options.rowLimit).resultSet(duration: start.duration(to: .now))
        }
        let stream = HranaStream(server)
        defer { bidFarewell(to: stream) }
        // Only asking about a statement can have effects in libSQL, so that also goes inside.
        let answers = try await stream.pipeline([.execute("BEGIN"), .describe(statement.text)], timeout: patience.statement)
        if let error = answers[0].error { throw server.error(error) }
        if let error = answers[1].error { throw statement.locating(server.error(error), in: statement.text) }
        guard answers[1].isReadOnly == true else { throw DBError.unsupported("This session is read-only, and the server says that the statement can write. It was not run.") }

        var reader = StepReader()
        (reader.rowLimit, reader.byteLimit) = (options.rowLimit, byteLimit)
        let steps = [HranaStep(statement.text, if: .isInTransaction), HranaStep("ROLLBACK", if: .isInTransaction)]
        try await reader.read(try await stream.cursor(steps, timeout: patience.statement), count: steps.count)
        if let error = reader.steps[0].error { throw statement.locating(server.error(error), in: statement.text) }
        guard reader.hasBegun else { throw DBError.connection("The server ended the transaction before the statement, so it was not run. Try again.") }
        guard reader.wasStopped || (reader.steps[0].hasEnded && (reader.steps[1].hasEnded || reader.steps[1].error != nil)) else { throw StepReader.cut }
        return Self.resultSet(reader, step: 0, start)
    }

    private static func resultSet(_ reader: StepReader, step: Int, _ start: ContinuousClock.Instant) -> ResultSet {
        var result = reader.steps[step].result.resultSet(duration: start.duration(to: .now))
        if reader.isTooLarge { result.notices.append("The result was cut at \(byteCount(reader.byteLimit)).") }
        return result
    }

    private static func limited(_ result: HranaResult, _ limit: Int?) -> HranaResult {
        guard let limit, result.rows.count > limit else { return result }
        var result = result
        (result.rows, result.isTruncated) = (Array(result.rows.prefix(limit)), true)
        return result
    }

    // MARK: Statements that can write

    private func run(_ statements: [UserStatement], _ options: ExecuteOptions) async throws -> [ResultSet] {
        if dialect == .singleRequests, statements.contains(where: \.controlsTransaction) {
            throw DBError.unsupported("This server does not keep transactions between requests: it saves each statement when it ends. Remove BEGIN, COMMIT, ROLLBACK and SAVEPOINT. Nothing was run.")
        }
        var results: [ResultSet] = []
        for statement in statements {
            let mayWrite = statement.readOnlyProblem != nil
            // In a transaction, only its end can save something.
            let isDoubtful = mayWrite && (transaction == nil || statement.savesTransaction)
            results.append(try await withLimit(options.timeout, mayWrite: isDoubtful) { try await $0.runAny(statement, mayWrite: mayWrite, options) })
        }
        guard transaction != nil else { return results }
        guard isInteractive else {
            endTransaction()
            throw DBError.unsupported("The statements left a transaction open. It was rolled back, so nothing of it was saved. End it with COMMIT.")
        }
        results[results.count - 1].notices.append("A transaction is open. The server undoes it when nothing runs for some seconds, or when it takes too long.")
        return results
    }

    /// All or nothing (TX-1).
    private func runAtomically(_ statements: [UserStatement], _ options: ExecuteOptions) async throws -> [ResultSet] {
        guard !statements.isEmpty else { return [] }
        guard transaction == nil else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back first.") }
        guard !statements.contains(where: \.controlsTransaction) else { throw DBError.unsupported("The statements already run in a transaction. Remove BEGIN, COMMIT and ROLLBACK. Nothing was run.") }
        guard dialect == .streams else { return try await runInOneRequest(statements, options) }
        do {
            _ = try await run(alone: UserStatement(text: "BEGIN"), options)
            guard transaction != nil else { throw DBError.unsupported("The server did not start a transaction, so nothing was run.") }
            var results: [ResultSet] = []
            for statement in statements {
                results.append(try await run(alone: statement, options))
                guard transaction != nil else { throw DBError.outcomeUnknown("The server ended the transaction, so what ran before may be saved.") }
            }
            _ = try await run(alone: UserStatement(text: "COMMIT"), options)
            return results
        } catch {
            // The server undoes what nobody commits.
            endTransaction()
            throw error
        }
    }

    private func run(alone statement: UserStatement, _ options: ExecuteOptions) async throws -> ResultSet {
        let mayWrite = statement.readOnlyProblem != nil
        return try await withLimit(options.timeout, mayWrite: mayWrite && statement.savesTransaction) { try await $0.runAny(statement, mayWrite: mayWrite, options) }
    }

    /// For a server that keeps nothing between requests.
    private func runInOneRequest(_ statements: [UserStatement], _ options: ExecuteOptions) async throws -> [ResultSet] {
        let start = ContinuousClock.now, commit = statements.count + 1
        let steps = [HranaStep("BEGIN")] + statements.enumerated().map { HranaStep($1.text, if: .ok($0)) }
            + [HranaStep("COMMIT", if: .ok(commit - 1)), HranaStep("ROLLBACK", if: .not(.ok(commit)))]
        return try await withLimit(options.timeout, mayWrite: true) { session in
            let answer: HranaResponse
            do {
                answer = try await session.server.pipeline([.batch(steps)], baton: nil, at: session.server.address, path: "v2/pipeline", timeout: session.patience.statement).responses[0]
            } catch let failure as HranaFailure where failure.kind == .doubtful {
                throw DBError.outcomeUnknown("\(failure.error.localizedDescription) It is not known if the changes were saved.")
            }
            if let error = answer.error { throw session.server.error(error) }
            guard answer.steps.count == steps.count, answer.stepErrors.count == steps.count else { throw DBError.outcomeUnknown("The server did not say if the changes were saved.") }
            for (index, statement) in statements.enumerated() { if let error = answer.stepErrors[index + 1] { throw statement.locating(session.server.error(error), in: statement.text) } }
            if let error = answer.stepErrors.lazy.compactMap(\.self).first { throw session.server.error(error) }
            guard answer.steps[commit] != nil else { throw DBError.outcomeUnknown("The server did not say if the changes were saved.") }
            return try zip(statements, answer.steps[1..<commit]).map { statement, step in
                guard let step else { throw HranaServer.unreadable }
                var result = Self.limited(step, options.rowLimit).resultSet(duration: start.duration(to: .now))
                result.affectedRows = statement.changesRows ? step.affectedRows : nil
                return result
            }
        }
    }

    private func endTransaction() {
        if let transaction { bidFarewell(to: transaction) }
        transaction = nil
    }

    private func runAny(_ statement: UserStatement, mayWrite: Bool, _ options: ExecuteOptions) async throws -> ResultSet {
        let start = ContinuousClock.now, stream = transaction ?? HranaStream(server), hadTransaction = transaction != nil
        do {
            var result = if dialect == .singleRequests { try await runAlone(statement, options) } else if mayWrite { try await runWrite(statement, on: stream, options) } else {
                try await runOwnRead(statement, on: stream, options)
            }
            result.duration = start.duration(to: .now)
            if !statement.changesRows { result.affectedRows = nil }
            return result
        } catch let failure as HranaFailure {
            // The baton was used, so nothing else can go through the stream.
            if !stream.isOpen || failure.kind != .refused { transaction = nil }
            bidFarewell(to: stream)
            guard failure.kind == .doubtful, mayWrite else { throw failure }
            if hadTransaction, !statement.savesTransaction {
                // Nobody will ever say COMMIT in it.
                throw failure.error == .cancelled ? failure.error : failure.error.adding("The open transaction was undone, so nothing of it was saved.")
            }
            let reason = if case .cancelled = failure.error { "The statement was stopped." } else { failure.error.localizedDescription }
            throw DBError.outcomeUnknown("\(reason) It is not known if the server made the change.")
        }
    }

    /// Through a pipeline, whose errors do not close the stream, and which also says whether the transaction goes on.
    private func runWrite(_ statement: UserStatement, on stream: HranaStream, _ options: ExecuteOptions) async throws -> ResultSet {
        let answers = try await stream.pipeline([.execute(statement.text), .isAutocommit], timeout: patience.statement)
        // SQLite undoes the whole transaction after some errors.
        let isOver = answers[1].isAutocommit ?? !statement.controlsTransaction
        transaction = isOver ? nil : stream
        if isOver { bidFarewell(to: stream) }
        if let error = answers[0].error {
            if error.code == "RESPONSE_TOO_LARGE" { throw HranaFailure(kind: .doubtful, error: server.error(error)) }
            throw explain(error, of: statement)
        }
        var result = Self.limited(answers[0].result, options.rowLimit).resultSet()
        result.affectedRows = answers[0].result.affectedRows
        return result
    }

    private func explain(_ error: HranaError, of statement: UserStatement) -> DBError {
        let explained = statement.locating(server.error(error), in: statement.text)
        return error.saysThatTheTransactionIsLost ? explained.adding("The open transaction was undone, so nothing of it was saved.") : explained
    }

    /// A read of a session that can write.
    private func runOwnRead(_ statement: UserStatement, on stream: HranaStream, _ options: ExecuteOptions) async throws -> ResultSet {
        let hasTransaction = transaction != nil, start = ContinuousClock.now
        if hasTransaction, let error = try await stream.pipeline([.describe(statement.text)], timeout: patience.statement)[0].error {
            // A cursor would close the stream because of a misspelled word.
            throw statement.locating(server.error(error), in: statement.text)
        }
        var reader = StepReader()
        (reader.rowLimit, reader.byteLimit, reader.readsToTheEnd) = (options.rowLimit, byteLimit, hasTransaction)
        do {
            try await reader.read(try await stream.cursor([HranaStep(statement.text), HranaStep("SELECT 1")], timeout: patience.statement), count: 2)
        } catch let failure as HranaFailure where failure.kind == .refused {
            throw HranaFailure(kind: .refused, error: statement.locating(failure.error, in: statement.text))
        }
        if !hasTransaction { bidFarewell(to: stream) }
        if let error = reader.steps[0].error {
            // The next change would be saved at once, and the user believes that it can still be undone.
            if error.saysThatTheTransactionIsLost { endTransaction() }
            throw explain(error, of: statement)
        }
        guard reader.wasStopped || (reader.steps[0].hasEnded && reader.steps[1].hasEnded) else { throw StepReader.cut }
        return Self.resultSet(reader, step: 0, start)
    }

    private func runAlone(_ statement: UserStatement, _ options: ExecuteOptions) async throws -> ResultSet {
        let reply = try await server.pipeline([.execute(statement.text)], baton: nil, at: server.address, path: "v2/pipeline", timeout: patience.statement)
        if let error = reply.responses[0].error { throw statement.locating(server.error(error), in: statement.text) }
        return Self.limited(reply.responses[0].result, options.rowLimit).resultSet()
    }

    // MARK: Groups of this app

    /// Statements that read, all of one moment.
    /// - Parameter statement: The one of the user, if it is one.
    private func group(_ statements: [String], statement: UserStatement? = nil) async throws -> [HranaResult] {
        // Each step only runs after the one before it.
        let steps = [HranaStep("BEGIN")] + statements.enumerated().map { HranaStep($1, if: .ok($0)) } + [HranaStep("ROLLBACK", if: .ok(0))]
        func explained(_ error: HranaError) -> DBError { statement.map { $0.locating(server.error(error), in: $0.text) } ?? server.error(error) }

        guard dialect == .streams else {
            let answer = try await server.pipeline([.batch(steps)], baton: nil, at: server.address, path: "v2/pipeline", timeout: patience.own).responses[0]
            if let error = answer.error ?? answer.stepErrors.lazy.compactMap(\.self).first { throw explained(error) }
            guard answer.steps.count == steps.count else { throw HranaServer.unreadable }
            return try answer.steps[1...statements.count].map { guard let step = $0 else { throw HranaServer.unreadable }; return step }
        }
        let stream = HranaStream(server)
        defer { bidFarewell(to: stream) }
        var reader = StepReader()
        reader.byteLimit = byteLimit
        try await reader.read(try await stream.cursor(steps, timeout: patience.own), count: steps.count)
        if let error = reader.steps.lazy.compactMap(\.error).first { throw explained(error) }
        guard !reader.isTooLarge else { throw DBError.unsupported("The answer has more than \(byteCount(byteLimit)).") }
        guard reader.steps.allSatisfy(\.hasEnded) else { throw StepReader.cut }
        return reader.steps[1...statements.count].map(\.result)
    }

    func read(_ statements: [String]) async throws -> [ResultSet] {
        guard !statements.isEmpty else { return [] }
        return try await perform { try await $0.group(statements).map { $0.resultSet() } }
    }

    // MARK: Catalog

    var catalog: SQLiteCatalog {
        let hidden = hidden
        return SQLiteCatalog(self, isHidden: { hidden.contains($0.folded) })
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await findHiddenTables()
        return try await catalog.objects()
    }

    /// A vector index has tables of its own, which nobody has to read, and which are made again with it.
    func findHiddenTables() async throws {
        let indexes = try await read(["SELECT name FROM sqlite_schema WHERE type = 'index' AND sql LIKE '%libsql_vector_idx%'"])[0].rows.compactMap { $0.first?.displayText?.folded }
        hidden = Set(["libsql_vector_meta_shadow", "libsql_wasm_func_table"] + indexes.flatMap { ["\($0)_shadow", "\($0)_shadow_idx"] })
    }

    // MARK: Rows

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        let columns = try await catalog.columns(of: request.object), start = ContinuousClock.now
        let sql = try SQLBuilder(dialect: .sqlite).browse(request, columns: columns), isNumbered = columns.contains(where: \.isRowNumber)
        var results = try await read([sql] + (isNumbered ? [RowGuard.mark(of: request.object.name)] : []))
        if isNumbered, case .text(let mark)? = results[1].rows.first?.first { marks[request.object.name.folded] = mark }
        for (index, column) in columns.enumerated() where index < results[0].columns.count && results[0].columns[index].typeName.isEmpty {
            (results[0].columns[index].typeName, results[0].columns[index].kind) = (column.typeName, column.kind)
        }
        results[0].duration = start.duration(to: .now)
        return results[0]
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        let columns = filter == .none ? [] : try await catalog.columns(of: object)
        return try await read([try SQLBuilder(dialect: .sqlite).count(object, filter: filter, columns: columns)]).total()
    }

    /// One batch: each change only runs after the check of the one before it, and nothing is saved unless all of them are good (DAT-5).
    func apply(_ changes: ChangeSet) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let statements = try SQLBuilder(dialect: .sqlite).statements(for: changes)
        guard !statements.isEmpty else { return }
        var sql = ["BEGIN IMMEDIATE"]
        if changes.usesRowNumbers {
            guard let mark = marks[changes.object.name.folded] else { throw RowGuard.otherTable }
            sql.append(RowGuard.sameTable(changes.object.name, mark: mark))
        }
        for (index, statement) in statements.enumerated() { sql += [statement, RowGuard.afterChange(index + 1)] }
        sql.append("COMMIT")
        let steps = sql.enumerated().map { HranaStep($1, if: $0 == 0 ? nil : .ok($0 - 1)) }
            + [HranaStep("ROLLBACK", if: dialect == .streams ? .isInTransaction : .not(.ok(sql.count - 1)))]
        let commit = sql.count - 1
        try await perform { try await $0.save(steps, commit: commit, changes: statements.count) }
    }

    private func save(_ steps: [HranaStep], commit: Int, changes: Int) async throws {
        guard transaction == nil else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back before saving changes.") }
        let answer: HranaResponse
        do {
            if dialect == .streams {
                let stream = HranaStream(server)
                defer { bidFarewell(to: stream) }
                answer = try await stream.pipeline([.batch(steps)], timeout: patience.statement)[0]
            } else {
                answer = try await server.pipeline([.batch(steps)], baton: nil, at: server.address, path: "v2/pipeline", timeout: patience.statement).responses[0]
            }
        } catch let failure as HranaFailure where failure.kind == .doubtful {
            throw DBError.outcomeUnknown("\(failure.error == .cancelled ? "The request was stopped." : failure.error.localizedDescription) It is not known if the changes were saved. Reload the table.")
        }
        if let error = answer.error { throw server.error(error).adding("Nothing was changed.") }
        guard answer.steps.count == steps.count, answer.stepErrors.count == steps.count else { throw DBError.outcomeUnknown("The server did not say if the changes were saved. Reload the table.") }
        if answer.steps[commit] != nil, answer.stepErrors[commit] == nil { return }
        guard let error = answer.stepErrors.lazy.compactMap(\.self).first else { throw DBError.outcomeUnknown("The server did not say if the changes were saved. Reload the table.") }
        throw RowGuard.conflict(in: error.message, of: changes) ?? server.error(error).adding("Nothing was changed.")
    }
}
