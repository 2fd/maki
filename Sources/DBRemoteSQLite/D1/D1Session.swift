import DBCore
import DBNet
import DBSQLite
import Foundation

/// A session with D1. There is no connection behind it, so its calls can overlap, and what fails in one says nothing about the next.
actor D1Session: RemoteSession {
    nonisolated let purpose: SessionPurpose
    nonisolated let service: D1Service
    /// It does not say the version of its SQLite: this is the one of its API.
    let serverInfo = ServerInfo(product: "Cloudflare D1", version: "API v4")
    let readOnlyGuarantee: ReadOnlyGuarantee
    /// Between two questions about an import.
    nonisolated let importPace: Duration
    private var isClosed = false
    private var calls: [Int: @Sendable () -> Void] = [:]
    private var lastCall = 0
    /// What each table was when somebody read rows that only their numbers tell apart.
    private var marks: [String: String] = [:]

    /// D1 keeps some of its own data in the database, in tables that nobody can read.
    static let isHidden: @Sendable (String) -> Bool = { $0.folded.hasPrefix("_cf_") }

    static func connect(_ service: D1Service, purpose: SessionPurpose, timeout: Duration, importPace: Duration = .seconds(1)) async throws -> D1Session {
        // The page of the database also opens for tokens that cannot read it.
        // An alarm here would only look like a failure to connect, and the next statement gives it too.
        _ = try await service.run([D1Statement(own: "SELECT 1")], mayWrite: false, readsOnly: false, timeout: timeout)
        let guarantee = purpose.isReadOnly ? try await D1Access.guarantee(service, timeout: timeout) : .unchecked
        return D1Session(service, purpose, guarantee, importPace)
    }

    private init(_ service: D1Service, _ purpose: SessionPurpose, _ guarantee: ReadOnlyGuarantee, _ importPace: Duration) {
        (self.service, self.purpose, readOnlyGuarantee, self.importPace) = (service, purpose, guarantee, importPace)
    }

    // MARK: State

    var isAlive: Bool { !isClosed }
    func userAccess() async throws -> UserAccess? { try await perform { [service] in try await D1Access.ask(service, timeout: .seconds(30)) } }
    func ping() async throws { _ = try await perform { [service, purpose] in try await service.run([D1Statement(own: "SELECT 1")], mayWrite: false, readsOnly: purpose.isReadOnly) } }
    /// Only this side stops waiting: D1 goes on.
    func cancel() { for stop in calls.values { stop() } }
    func close() {
        isClosed = true
        cancel()
    }

    func perform<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        guard !isClosed else { throw DBError.connection("The session is closed.") }
        let work = Task { try await body() }
        lastCall += 1
        let id = lastCall
        calls[id] = { work.cancel() }
        defer { calls[id] = nil }
        do { return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() } } catch { throw error.asDBError }
    }

    // MARK: Statements

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let statements = UserStatement.all(in: text)
        guard !purpose.isReadOnly else {
            guard statements.count <= 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
            guard let statement = statements.first else { return [] }
            if let problem = statement.readOnlyProblem { throw DBError.unsupported("This session is read-only. \(problem)") }
            return [try await run(statement, sending: try D1Statement(reading: statement.text), options)]
        }
        guard !statements.contains(where: \.controlsTransaction) else {
            throw DBError.unsupported("D1 has no transactions from outside of a Worker: it saves each statement when it ends. Remove BEGIN, COMMIT, ROLLBACK and SAVEPOINT. Nothing was run.")
        }
        if options.isAtomic { return try await runTogether(statements, options) }
        var results: [ResultSet] = []
        for statement in statements { results.append(try await run(statement, sending: D1Statement(writing: statement.text), options)) }
        return results
    }

    private func run(_ statement: UserStatement, sending sent: D1Statement, _ options: ExecuteOptions) async throws -> ResultSet {
        let mayWrite = statement.readOnlyProblem != nil, start = ContinuousClock.now
        do {
            guard let result = try await perform({ [service, purpose] in
                try await service.run([sent], mayWrite: mayWrite, readsOnly: purpose.isReadOnly, timeout: options.timeout, rowLimit: options.rowLimit)
            }).first else {
                throw DBError.protocolViolation("D1 gave no result.")
            }
            return Self.resultSet(result, of: statement, duration: start.duration(to: .now))
        } catch let error as DBError {
            throw statement.locating(error, in: sent.sql)
        }
    }

    /// All or nothing (TX-1): D1 saves the statements of one request together.
    private func runTogether(_ statements: [UserStatement], _ options: ExecuteOptions) async throws -> [ResultSet] {
        guard let first = statements.first else { return [] }
        let sent = statements.map { D1Statement(writing: $0.text) }, mayWrite = statements.contains { $0.readOnlyProblem != nil }, start = ContinuousClock.now
        do {
            let results = try await perform { [service] in try await service.run(sent, mayWrite: mayWrite, readsOnly: false, timeout: options.timeout, rowLimit: options.rowLimit) }
            return zip(statements, results).map { Self.resultSet($1, of: $0, duration: start.duration(to: .now)) }
        } catch let error as DBError {
            // D1 does not say which one failed.
            throw statements.count == 1 ? first.locating(error, in: sent[0].sql) : error
        }
    }

    private static func resultSet(_ result: D1Result, of statement: UserStatement, duration: Duration) -> ResultSet {
        var set = resultSet(result, duration: duration)
        if statement.changesRows { set.affectedRows = result.changes }
        if !result.roundedColumns.isEmpty {
            let names = result.roundedColumns.sorted().map { result.columns[$0] }
            set.notices.append("D1 rounds whole numbers above 9,007,199,254,740,991, so the ones marked with \(D1Result.approximately) are not exact: \(quotedList(names)). "
                + "To see every digit, ask for the number as text, as in CAST(id AS TEXT).")
        }
        return set
    }

    private static func resultSet(_ result: D1Result, duration: Duration) -> ResultSet {
        let columns = result.columns.enumerated().map { index, name in
            ResultColumn(name: name, kind: SQLiteDeclaredType.kind(of: result.rows.lazy.map { $0[index] }))
        }
        return ResultSet(columns: columns, rows: result.rows, commandTag: columns.isEmpty ? "OK" : nil, duration: duration, isTruncated: result.isTruncated, rowsRead: result.rowsRead)
    }

    // MARK: Catalog

    nonisolated var catalog: SQLiteCatalog { SQLiteCatalog(self, pragmas: .statements, isHidden: Self.isHidden) }
    nonisolated func listObjects(schema: String?) async throws -> [ObjectInfo] { try await catalog.objects() }

    /// D1 names no limit for a group.
    private static let largestGroup = 50

    func read(_ statements: [String]) async throws -> [ResultSet] {
        guard !statements.isEmpty else { return [] }
        return try await perform { [service, purpose] in
            var results: [ResultSet] = []
            for start in stride(from: 0, to: statements.count, by: Self.largestGroup) {
                let group = statements[start..<min(start + Self.largestGroup, statements.count)].map { D1Statement(own: $0) }
                results += try await service.run(group, mayWrite: false, readsOnly: purpose.isReadOnly).map { Self.resultSet($0, duration: .zero) }
            }
            return results
        }
    }

    // MARK: Rows

    /// The most that the result of D1 can have.
    static let mostColumns = 100

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        let columns = try await catalog.columns(of: request.object)
        let sql = try SQLBuilder(dialect: .sqlite).browse(request, columns: columns)
        let cells = ExactCells(columns: columns.map(\.name.asIdentifier))
        let isExact = cells.width <= Self.mostColumns && cells.list(isNamed: true).utf8.count + sql.utf8.count < LongStatement.limit
        let table = request.object.name, isNumbered = columns.contains(where: \.isRowNumber), start = ContinuousClock.now
        var statements = [D1Statement(own: isExact ? "SELECT \(cells.list(isNamed: true)) FROM (\(sql))" : sql)]
        if isNumbered { statements.append(D1Statement(own: RowGuard.mark(of: table))) }
        let results = try await perform { [service, purpose, statements] in try await service.run(statements, mayWrite: false, readsOnly: purpose.isReadOnly) }

        var result = results[0]
        if isNumbered, case .text(let mark)? = results[1].rows.first?.first { marks[table.folded] = mark }
        var notices: [String] = []
        if isExact {
            result.rows = try result.rows.map { try cells.read($0).cells.map(\.value) }
            result.columns = Array(result.columns.prefix(columns.count))
        } else if !result.roundedColumns.isEmpty {
            notices.append("D1 rounds large whole numbers, and it takes no more columns in this query to ask for their digits. The ones marked with \(D1Result.approximately) are not exact.")
        }
        var set = Self.resultSet(result, duration: start.duration(to: .now))
        for (index, column) in columns.enumerated() where index < set.columns.count { (set.columns[index].typeName, set.columns[index].kind) = (column.typeName, column.kind) }
        set.notices = notices
        return set
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        let columns = filter == .none ? [] : try await catalog.columns(of: object)
        return try await read([try SQLBuilder(dialect: .sqlite).count(object, filter: filter, columns: columns)]).total()
    }

    /// One group of statements, which D1 saves whole or not at all (DAT-5).
    func apply(_ changes: ChangeSet) async throws {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let statements = try SQLBuilder(dialect: .sqlite).statements(for: changes)
        guard !statements.isEmpty else { return }
        var group: [D1Statement] = []
        if changes.usesRowNumbers {
            guard let mark = marks[changes.object.name.folded] else { throw RowGuard.otherTable }
            group.append(D1Statement(own: RowGuard.sameTable(changes.object.name, mark: mark)))
        }
        for (index, sql) in statements.enumerated() { group += [D1Statement(writing: sql), D1Statement(own: RowGuard.afterChange(index + 1))] }
        do {
            _ = try await perform { [service, group] in try await service.run(group, mayWrite: true, readsOnly: false) }
        } catch DBError.server(let error) {
            throw RowGuard.conflict(in: error.message, of: statements.count) ?? DBError.server(error).adding("Nothing was changed.")
        }
    }
}
