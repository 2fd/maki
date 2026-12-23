import DBCore
import DBLanguage
import SQLite3

extension SQLiteSession: SQLiteReading {
    nonisolated var catalog: SQLiteCatalog { SQLiteCatalog(self) }

    /// All of one moment.
    nonisolated func read(_ statements: [String]) async throws -> [ResultSet] { try await leavingWhenStuck { try await self.readAtOnce(statements) } }

    private func readAtOnce(_ statements: [String]) async throws -> [ResultSet] {
        try await perform { handle in
            try reading(handle) {
                try handle.withLowLimits {
                    try statements.map { sql in
                        var end = 0
                        guard let statement = try handle.prepare(try SQLText(sql), from: 0, end: &end) else { return ResultSet() }
                        let result = try collect(statement, on: handle, options: ExecuteOptions())
                        guard !result.isTruncated else { throw DBError.unsupported("The database has too many objects for this app.") }
                        return result
                    }
                }
            }
        }
    }

    // MARK: Lists

    nonisolated func listDatabases() async throws -> [String] { [] }
    nonisolated func listSchemas() async throws -> [String] { [] }
    nonisolated func useDatabase(_ name: String) async throws { throw DBError.unsupported("A SQLite file is only one database.") }
    nonisolated func listObjects(schema: String?) async throws -> [ObjectInfo] { try await catalog.objects() }
    nonisolated func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await catalog.structure(of: object) }

    // MARK: Rows

    nonisolated func browse(_ request: BrowseRequest) async throws -> ResultSet {
        let columns = try await catalog.columns(of: request.object)
        let sql = try SQLText(try SQLBuilder(dialect: .sqlite).browse(request, columns: columns))
        return try await leavingWhenStuck { try await self.browse(request.object, sql, columns) }
    }

    private func browse(_ object: ObjectRef, _ sql: SQLText, _ columns: [ColumnInfo]) async throws -> ResultSet {
        try await perform { handle in
            try reading(handle) {
                if columns.contains(where: \.isRowNumber) { rowNumbers[object.name.folded] = try handle.text("PRAGMA main.schema_version") }
                var result = try runRead(sql, on: handle, options: ExecuteOptions()).first ?? ResultSet()
                result.notices += takeNotices()
                return result
            }
        }
    }

    nonisolated func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        let columns = filter == .none ? [] : try await catalog.columns(of: object)
        let sql = try SQLBuilder(dialect: .sqlite).count(object, filter: filter, columns: columns)
        do {
            return RowCount(value: try await number(sql, timeout: tuning.countLimit), isEstimate: false)
        } catch DBError.timeout(let reason) where filter == .none {
            // The rows of a table are numbered, and the last number is found at once. It is more than the rows if some were deleted.
            do {
                return RowCount(value: try await number("SELECT max(rowid) FROM \(object.name.asIdentifier)", timeout: tuning.countLimit), isEstimate: true)
            } catch let error as DBError where error != .cancelled {
                throw DBError.timeout(reason) // `WITHOUT ROWID`, or a view.
            }
        }
    }

    private nonisolated func number(_ sql: String, timeout: Duration) async throws -> Int {
        let sql = try SQLText(sql)
        return try await leavingWhenStuck { try await self.number(sql, timeout) }
    }

    private func number(_ sql: SQLText, _ timeout: Duration) async throws -> Int {
        try await perform { handle in
            let result = try runRead(sql, on: handle, options: ExecuteOptions(timeout: timeout)).first
            guard let number = result?.rows.first?.first?.wholeNumber else { throw DBError.protocolViolation("SQLite did not count the rows.") }
            return max(0, Int(number))
        }
    }

    // MARK: Changes

    nonisolated func preview(_ changes: ChangeSet) async throws -> [String] { try SQLBuilder(dialect: .sqlite).statements(for: changes) }

    /// Runs the statements of `preview` in one transaction (DAT-4, DAT-5).
    nonisolated func apply(_ changes: ChangeSet) async throws {
        guard !isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let statements = try SQLBuilder(dialect: .sqlite).statements(for: changes).map { try SQLText($0) }
        guard !statements.isEmpty else { return }
        try await leavingWhenStuck { try await self.apply(statements, of: changes) }
    }

    private func apply(_ statements: [SQLText], of changes: ChangeSet) async throws {
        try await perform { handle in
            guard !handle.isInTransaction else {
                throw DBError.unsupported("This session has an open transaction. Commit it or roll it back before saving changes.")
            }
            do {
                // Asking for the lock now: a transaction that starts as a reader can fail at once when it wants to write.
                try handle.run("BEGIN IMMEDIATE")
                try checkRowNumbers(of: changes, on: handle)
                handle.guardian.mode = .person
                for (index, sql) in statements.enumerated() { try applyOne(sql, position: "Change \(index + 1) of \(statements.count)", on: handle) }
                handle.guardian.mode = .app
                try handle.run("COMMIT")
            } catch {
                handle.guardian.mode = .app
                handle.rollBack()
                throw error
            }
        }
    }

    /// `VACUUM` can give other numbers to the rows, also when another app runs it, and it always changes the version of the schema.
    private func checkRowNumbers(of changes: ChangeSet, on handle: SQLiteHandle) throws {
        let numbers = Set(changes.columns.filter(\.isRowNumber).map(\.name))
        let usesThem = changes.changes.contains { change in
            switch change {
            case .update(let identity, _), .delete(let identity), .replaceDocument(let identity, _): !numbers.isDisjoint(with: identity.keys)
            case .insert, .insertDocument: false
            }
        }
        guard usesThem, try handle.text("PRAGMA main.schema_version") != rowNumbers[changes.object.name.folded] else { return }
        throw DBError.conflict("The database changed since the rows were read, and SQLite may have numbered them again. Reload the table before saving.")
    }

    private func applyOne(_ sql: SQLText, position: String, on handle: SQLiteHandle) throws {
        do {
            var end = 0
            guard let statement = try handle.prepare(sql, from: 0, end: &end), end == sql.count else { throw DBError.unsupported("\(position) is not one statement.") }
            while try handle.step(statement) {}
        } catch DBError.server(var error) {
            error.detail = position
            throw DBError.server(error)
        }
        // Without what a trigger or a foreign key changed in turn.
        let affected = sqlite3_changes64(handle.pointer)
        guard affected == 1 else {
            throw DBError.conflict("\(position) matched \(affected) rows instead of one: the row changed or was deleted meanwhile.")
        }
    }
}
