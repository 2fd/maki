import DBCore
import Foundation
import SQLite3

extension SQLiteSession {
    /// The timeout counts for each statement. Error positions are offsets in `text`, also when it has several statements.
    nonisolated func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let sql = try SQLText(text)
        return try await leavingWhenStuck { try await self.execute(sql, options) }
    }

    private func execute(_ sql: SQLText, _ options: ExecuteOptions) async throws -> [ResultSet] {
        try await perform { handle in
            var results = isReadOnly ? try runRead(sql, on: handle, options: options) : options.isAtomic ? try runAtomically(sql, on: handle, options: options) : try runAll(sql, on: handle, options: options)
            if let last = results.indices.last { results[last].notices += takeNotices() }
            return results
        }
    }

    /// One statement that only reads (LITE-2).
    func runRead(_ sql: SQLText, on handle: SQLiteHandle, options: ExecuteOptions) throws -> [ResultSet] {
        interruption.limit(to: options.timeout)
        return try reading(handle) {
            var end = 0
            guard let statement = try handle.prepare(sql, from: 0, end: &end) else { return [] }
            guard statement.isReadOnly else { throw DBError.unsupported("This session is read-only, and SQLite says that the statement can write.") }
            // SQLite says what else there is, and not a reading of this app.
            guard try isBlank(sql, from: end, on: handle) else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
            return [try collect(statement, on: handle, options: options)]
        }
    }

    private func isBlank(_ sql: SQLText, from start: Int, on handle: SQLiteHandle) throws -> Bool {
        var end = 0
        do {
            if let _ = try handle.prepare(sql, from: start, end: &end) { return false }
            return true
        } catch DBError.server, DBError.unsupported {
            return false
        }
    }

    /// All or nothing (TX-1). SQLite says whether the transaction is still open, also after an error that ends it.
    private func runAtomically(_ sql: SQLText, on handle: SQLiteHandle, options: ExecuteOptions) throws -> [ResultSet] {
        guard !handle.isInTransaction else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back first.") }
        try handle.run("BEGIN")
        do {
            let results = try runAll(sql, on: handle, options: options)
            try handle.run("COMMIT")
            return results
        } catch {
            handle.rollBack()
            throw error
        }
    }

    private func runAll(_ sql: SQLText, on handle: SQLiteHandle, options: ExecuteOptions) throws -> [ResultSet] {
        handle.guardian.mode = purpose.isInteractive ? .person : .agent
        defer { handle.guardian.mode = .app }
        var results: [ResultSet] = [], start = 0, end = 0
        while true {
            // One at a time, because a statement can need what the one before it made.
            interruption.limit(to: options.timeout)
            let hadTransaction = handle.isInTransaction
            do {
                guard let statement = try handle.prepare(sql, from: start, end: &end) else { break }
                results.append(try collect(statement, on: handle, options: options))
            } catch let error as DBError where hadTransaction && !handle.isInTransaction {
                throw error.adding("SQLite rolled back the open transaction.")
            }
            // What follows would be saved at once.
            if options.isAtomic, !handle.isInTransaction { throw DBError.outcomeUnknown("A statement ended the transaction, so what ran before it may be saved. The rest did not run.") }
            start = end
        }
        if !options.isAtomic, !purpose.isInteractive, handle.isInTransaction {
            handle.rollBack()
            throw DBError.unsupported("The statements left a transaction open. It was rolled back, so nothing of it was saved. End it with COMMIT.")
        }
        return results
    }

    // MARK: Results

    /// Runs a statement to its end and keeps what it gives, up to the limits.
    func collect(_ statement: borrowing SQLiteHandle.Statement, on handle: SQLiteHandle, options: ExecuteOptions) throws -> ResultSet {
        let clock = ContinuousClock(), start = clock.now
        let changesRows = handle.guardian.findings.changesRows && !statement.isReadOnly && !statement.isExplain
        let indices = 0..<statement.columnCount
        let maximum = purpose.isInteractive ? tuning.resultBytes : tuning.agentResultBytes
        var result = ResultSet(), bytes = 0, hasBrokenText = false
        while try handle.step(statement) {
            // What it changes is done only when it ends.
            if result.isTruncated { continue }
            if let limit = options.rowLimit, result.rows.count >= limit {
                result.isTruncated = true
                if statement.isReadOnly { break }
                continue
            }
            let row = Row(statement: statement.pointer)
            // Before taking the values, because one row can have many that are huge.
            bytes += indices.reduce(Self.rowOverhead) { $0 + Self.valueOverhead + row.size($1) }
            guard bytes <= maximum else {
                result.isTruncated = true
                result.notices.append("The result was cut at \(maximum >> 20) MB.")
                if statement.isReadOnly { break }
                continue
            }
            result.rows.append(indices.map { index in
                let value = row.value(index)
                if case .bytes = value, row.storage(index) == .text { hasBrokenText = true }
                return value
            })
        }
        if hasBrokenText { result.notices.append("Some text is not UTF-8, so it is shown as bytes.") }
        result.columns = indices.map { index in
            let declared = statement.declaredType(index)
            let kind = declared.map(SQLiteDeclaredType.kind) ?? SQLiteDeclaredType.kind(of: result.rows.lazy.map { $0[index] })
            return ResultColumn(name: statement.columnName(index), typeName: declared ?? "", kind: kind)
        }
        if changesRows { result.affectedRows = Int(sqlite3_changes64(handle.pointer)) }
        if indices.isEmpty { result.commandTag = "OK" }
        result.duration = start.duration(to: clock.now)
        return result
    }

    /// About what Swift takes for them, besides their contents.
    private static let rowOverhead = 32, valueOverhead = 24
}
