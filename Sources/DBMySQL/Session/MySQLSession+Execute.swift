import DBCore
import DBLanguage
import Foundation

extension MySQLSession {
    /// The timeout counts for each statement. Error positions are offsets in `text`, also when it has several statements.
    public func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let statements = StatementSplitter.split(text, language: .sql(.mysql))
        guard !purpose.isReadOnly || statements.count <= 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
        guard !statements.isEmpty else { return [] }
        return try await exclusively {
            try await ensureConnected()
            if options.isAtomic, !purpose.isReadOnly { return try await runAtomically(statements, options: options) }
            return try await runEach(statements, options: options)
        }
    }

    private func runEach(_ statements: [SourceStatement], options: ExecuteOptions) async throws -> [ResultSet] {
        var results: [ResultSet] = []
        for (index, statement) in statements.enumerated() {
            // Reconnecting in the middle of a script would lose the variables and tables that its first part made.
            guard link.isOpen else { throw DBError.connection("The connection was lost before statement \(index + 1). The previous ones ran.") }
            do {
                results += try await run(statement.text, options: options)
                if options.isAtomic, await !link.status.contains(.inTransaction) {
                    throw DBError.outcomeUnknown("The server ended the transaction when it ran statement \(index + 1), so what ran until then may be saved.")
                }
            } catch DBError.server(var error) {
                error.position = SyntaxErrorLocator.position(in: statement.text, message: error.message).map { $0 + statement.range.lowerBound }
                throw DBError.server(error)
            }
        }
        return results
    }

    /// All or nothing (TX-1). MySQL saves everything until then when it runs some statements, and it only shows in its flags.
    private func runAtomically(_ statements: [SourceStatement], options: ExecuteOptions) async throws -> [ResultSet] {
        guard await !link.status.contains(.inTransaction) else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back first.") }
        _ = try await send("START TRANSACTION", .protected)
        let results: [ResultSet]
        do { results = try await runEach(statements, options: options) } catch {
            let isLost = !link.isOpen, isUndone = await rollBack()
            await noteTransaction()
            if !isUndone { throw DBError.outcomeUnknown("\(error.localizedDescription) A table has no transactions, so some changes were kept.") }
            // Without a COMMIT, the server undoes it when it notices that nobody is there.
            if isLost, case DBError.outcomeUnknown = error { throw DBError.connection("The connection was lost before the end of the transaction, so it was not saved.") }
            throw error
        }
        do { try await commit() } catch {
            await rollBack()
            await noteTransaction()
            throw error
        }
        await noteTransaction()
        return results
    }

    /// One statement, in a transaction that the server keeps read-only when the session is.
    /// `isGenerated` is for the queries of `browse` and `count`, which can be repeated without a risk.
    func run(_ sql: String, options: ExecuteOptions, isGenerated: Bool = false) async throws -> [ResultSet] {
        let shape = StatementShape(sql)
        let role = isGenerated ? StatementRole.introspection : .user(isRead: shape.isRead)
        if purpose.isReadOnly {
            if let violation = shape.readOnlyViolation { throw DBError.unsupported(violation) }
            return try await inReadOnlyTransaction(timeout: options.timeout) { try await runAndDescribe(sql, shape, role, options: options) }
        }
        if !shape.isRead { columnCache = [:] }
        let results = try await runAndDescribe(sql, shape, role, options: options)
        await noteTransaction()
        return results
    }

    private func runAndDescribe(_ sql: String, _ shape: StatementShape, _ role: StatementRole, options: ExecuteOptions) async throws -> [ResultSet] {
        let clock = ContinuousClock()
        let start = clock.now
        let results = try await send(sql, role, rowLimit: options.rowLimit, timeout: options.timeout)
        let duration = start.duration(to: clock.now)

        // The statement is done. A problem from here on must not hide its result, only the connection is given up.
        var notices: [String] = []
        if let count = results.last?.warningCount, count > 0, !shape.showsDiagnostics { notices += await warnings(count: count) }
        if shape.mayChangeSession, link.isOpen {
            do { try await refreshState(announcing: true) } catch { link.close() }
        }
        notices += takeNotices()

        var sets = results.map { result in
            var set = ResultSet(columns: result.columns, rows: result.rows, affectedRows: result.affectedRows.map(Int.init(clamping:)),
                                commandTag: result.columns.isEmpty ? result.info ?? "OK" : nil, duration: duration, isTruncated: result.truncation != nil)
            if result.truncation == .byteLimit { set.notices = ["The result was cut at \(tuning.limits.bytes >> 20) MB."] }
            return set
        }
        if let last = sets.indices.last { sets[last].notices += notices }
        return sets
    }

    private func warnings(count: Int) async -> [String] {
        let shown = 50
        guard let rows = try? await rows("SHOW WARNINGS LIMIT \(shown)") else { return [] }
        let texts = rows.compactMap { row in
            row.count == 3 ? "\(row[0].text ?? "Warning") \(row[1].text ?? ""): \(row[2].text ?? "")" : nil
        }
        return texts + (count > shown ? ["\(count - shown) more warnings."] : [])
    }

    // MARK: Read-only

    /// Wraps `body` in `START TRANSACTION READ ONLY` and always rolls back. Refuses to run it when the server does not confirm that
    /// the transaction is read-only (RO-3): some compatible servers accept the words and then allow writes.
    private func inReadOnlyTransaction<Value: Sendable>(timeout: Duration?, _ body: () async throws -> Value) async throws -> Value {
        try checkCancellation()
        try await limitTime(to: timeout)
        do {
            _ = try await send("START TRANSACTION READ ONLY", .protected)
        } catch DBError.server(let error) {
            throw DBError.unsupported("The server refused a read-only transaction, so nothing ran: \(error.message)")
        }
        let status = await link.status
        do {
            guard status.isSuperset(of: [.inTransaction, .inReadOnlyTransaction]) else {
                throw DBError.unsupported("\(lackOfProof), so nothing ran. Read-only sessions and agents cannot run statements on this server.")
            }
            let value = try await body()
            await rollBack()
            return value
        } catch {
            await rollBack()
            throw error
        }
    }

    /// Closes the connection when it fails: the state of the session would be unknown. Returns false when some change stays.
    @discardableResult
    func rollBack() async -> Bool {
        guard link.isOpen else { return true }
        guard let results = try? await send("ROLLBACK", .protected) else { link.close(); return true }
        return results.allSatisfy { $0.warningCount == 0 }
    }

    /// A limit in the server, in case this app is not there to stop the statement. Servers without one are fine.
    private func limitTime(to timeout: Duration?) async throws {
        // Longer than the timeout, so that the app is the one that stops the statement and explains it.
        let limit = min(max(timeout ?? .seconds(3600), .zero), .seconds(86_400)) + .seconds(5)
        guard hasTimeLimit, limit != currentTimeLimit else { return }
        let sql = serverInfo.product == "MariaDB" ? "SET SESSION max_statement_time = \(limit.components.seconds)"
            : "SET SESSION max_execution_time = \(limit.components.seconds * 1000)"
        do {
            _ = try await send(sql, .protected)
            currentTimeLimit = limit
        } catch DBError.server {
            hasTimeLimit = false
        }
    }
}
