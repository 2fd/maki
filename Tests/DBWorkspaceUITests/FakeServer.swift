import DBCore
import struct DBCore.SortOrder
import Foundation
import Synchronization

/// Calls that a test can hold or break.
enum Operation: Hashable, Sendable {
    case open, listDatabases, useDatabase, listSchemas, listObjects, describe, browse, count, preview, apply, execute, estimate, scanKeys, readKey, mutate, access
}

struct Executed: Sendable, Equatable {
    let text: String
    let limit: Int?
    let database: String
}

struct FakeTable: Sendable {
    var structure: ObjectStructure
    var rows: [ResultRow]
    /// Of a collection of MongoDB.
    var documents: [String]?
    var ref: ObjectRef { structure.ref }
}

/// Opens when the test says so. Waiting ignores cancellation on purpose: the worst server answers late anyway.
final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiting.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            defer { state = (true, []) }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }
}

/// A database server in memory. The test decides what fails, what waits and when the connection drops.
final class FakeServer: SessionProviding {
    struct State: Sendable {
        var databases: [String: [FakeTable]]
        var schemas = ["public", "audit"]
        /// What the server says that a table has, instead of the truth.
        var count: Int?
        /// No answer to a browse has more rows than this, as when MySQL cuts one that is too large.
        var largestAnswer: Int?
        /// Errors by operation, one for each call.
        var failures: [Operation: [DBError]] = [:]
        /// Applied to the next call, which waits there.
        var gates: [Operation: [Gate]] = [:]
        var calls: [Operation] = []
        /// Calls whose task was cancelled while they waited.
        var cancelled: [Operation] = []
        /// The same, as soon as it happens and not when the call goes on.
        var cancelRequests: [Operation] = []
        var requests: [BrowseRequest] = []
        var purposes: [SessionPurpose] = []
        var applied: [(database: String, changes: ChangeSet)] = []
        var sessions: [FakeSession] = []
        var executed: [Executed] = []
        /// The connection drops right after the next statement works.
        var dropsAfterExecuting = false
        /// A change to a database that is not there ends the session, as in PostgreSQL.
        var dropsAfterFailedChange = false
        /// Answers by statement, for the ones that `FakeSession.answer` does not know.
        var answers: [String: [ResultSet]] = [:]
        /// What BigQuery says of each statement. The others are small.
        var estimates: [String: QueryEstimate] = [:]
        var estimated: [String] = []
        var guarantee = ReadOnlyGuarantee.unchecked
        /// By database.
        var access: [String: UserAccess] = [:]
        var chargesForReading = false
        /// Of every browse.
        var rowsRead: Int?
        /// Of Redis and Memcached, by database.
        var keys: [String: [Data: FakeKey]] = [:]
        /// Memcached servers can refuse to list their keys.
        var allowsListing = true
        var scans: [FakeScan] = []
        var mutations: [KeyMutation] = []
    }

    let state: Mutex<State>

    init(_ tables: [FakeTable] = [.users()], others: [String: [FakeTable]] = [:]) {
        state = Mutex(State(databases: others.merging(["shop": tables]) { _, new in new }))
    }

    func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        state.withLock { $0.purposes.append(purpose) }
        try await enter(.open)
        if config.engine.isKeyValue { return FakeKeySession(server: self, engine: config.engine, purpose: purpose, database: config.database ?? "0") }
        // MySQL is the only one that can be in none.
        let session = FakeSession(server: self, engine: config.engine, purpose: purpose, database: config.database ?? (config.engine == .mysql ? nil : "shop"), isOneDatabase: !config.hasDatabases,
                                  readOnlyGuarantee: state.withLock(\.guarantee))
        state.withLock { $0.sessions.append(session) }
        return session
    }

    /// Counts the call, waits at the gate and fails if the test asked for it.
    func enter(_ operation: Operation) async throws {
        let (gate, failure) = state.withLock { state in
            state.calls.append(operation)
            return (state.gates[operation].flatMap { $0.isEmpty ? nil : $0[0] }, state.failures[operation].flatMap { $0.isEmpty ? nil : $0[0] })
        }
        state.withLock { state in
            if gate != nil { state.gates[operation]?.removeFirst() }
            if failure != nil { state.failures[operation]?.removeFirst() }
        }
        await withTaskCancellationHandler { await gate?.wait() } onCancel: { state.withLock { $0.cancelRequests.append(operation) } }
        if Task.isCancelled { state.withLock { $0.cancelled.append(operation) } }
        if let failure { throw failure }
    }

    // MARK: For the tests

    func fail(_ operation: Operation, _ errors: DBError...) { state.withLock { $0.failures[operation, default: []] += errors } }
    func hold(_ operation: Operation) -> Gate {
        let gate = Gate()
        state.withLock { $0.gates[operation, default: []].append(gate) }
        return gate
    }
    func calls(_ operation: Operation) -> Int { state.withLock { $0.calls.count { $0 == operation } } }
    var cancelled: [Operation] { state.withLock(\.cancelled) }
    var requests: [BrowseRequest] { state.withLock(\.requests) }
    var applied: [(database: String, changes: ChangeSet)] { state.withLock(\.applied) }
    var purposes: [SessionPurpose] { state.withLock(\.purposes) }
    var executed: [Executed] { state.withLock(\.executed) }
    func dropsAfterExecuting() { state.withLock { $0.dropsAfterExecuting = true } }
    func dropsAfterFailedChange() { state.withLock { $0.dropsAfterFailedChange = true } }
    func answer(_ text: String, _ results: ResultSet...) { state.withLock { $0.answers[text] = results } }
    func rows(of name: String, in database: String = "shop") -> [ResultRow] {
        state.withLock { $0.databases[database]?.first { $0.ref.name == name }?.rows ?? [] }
    }
    func documents(of name: String) -> [String] { state.withLock { $0.databases["shop"]?.first { $0.ref.name == name }?.documents ?? [] } }
    func setRows(_ rows: [ResultRow], of name: String) {
        state.withLock { state in
            guard let index = state.databases["shop"]?.firstIndex(where: { $0.ref.name == name }) else { return }
            state.databases["shop"]?[index].rows = rows
        }
    }
    /// As when the server restarts: open sessions are of no use.
    func dropSessions() async {
        for session in state.withLock(\.sessions) { await session.drop() }
    }
}

actor FakeSession: QueryEstimating {
    nonisolated let engine: Engine
    /// As a file or a service: it has no name for its database.
    private let isOneDatabase: Bool
    let readOnlyGuarantee: ReadOnlyGuarantee
    var chargesForReading: Bool { server.state.withLock(\.chargesForReading) }
    nonisolated let purpose: SessionPurpose
    private let server: FakeServer
    private var database: String?
    private(set) var isAlive = true

    init(server: FakeServer, engine: Engine, purpose: SessionPurpose, database: String?, isOneDatabase: Bool, readOnlyGuarantee: ReadOnlyGuarantee) {
        self.isOneDatabase = isOneDatabase
        self.readOnlyGuarantee = readOnlyGuarantee
        self.server = server
        self.engine = engine
        self.purpose = purpose
        self.database = database
    }

    func drop() { isAlive = false }

    func userAccess() async throws -> UserAccess? {
        guard server.state.withLock({ !$0.access.isEmpty }) else { return nil }
        try await enter(.access)
        return server.state.withLock { $0.access[database ?? ""] }
    }

    private func enter(_ operation: Operation) async throws {
        guard isAlive else { throw DBError.connection("The connection dropped.") }
        do {
            try await server.enter(operation)
        } catch let error as DBError {
            switch error {
            case .connection, .outcomeUnknown: isAlive = false
            default: break
            }
            throw error
        }
    }

    private func table(_ object: ObjectRef) throws -> FakeTable {
        guard let table = server.state.withLock({ $0.databases[database ?? ""]?.first { $0.ref.name == object.name && $0.ref.schema == object.schema } }) else {
            throw DBError.server(ServerError(message: "relation \"\(object.name)\" does not exist", code: "42P01"))
        }
        return table
    }

    var serverInfo: ServerInfo { ServerInfo(product: engine.displayName, version: "17.2") }
    var currentDatabase: String? { isOneDatabase ? nil : database }

    func estimate(_ text: String) async throws -> QueryEstimate {
        server.state.withLock { $0.estimated.append(text) }
        try await enter(.estimate)
        try Task.checkCancellation()
        return server.state.withLock { $0.estimates[text] } ?? QueryEstimate(scan: .atMost(1 << 20), cost: .init(amount: 0.00001), billingProject: "acme", region: "US", kind: .read, statementType: "SELECT")
    }
    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        server.state.withLock { $0.executed.append(Executed(text: text, limit: options.rowLimit, database: database ?? "")) }
        try await enter(.execute)
        guard isAlive else { throw DBError.outcomeUnknown("The session was closed.") }
        guard !Task.isCancelled else { throw DBError.cancelled }
        let results = try answer(text, limit: options.rowLimit)
        if server.state.withLock(\.dropsAfterExecuting) { isAlive = false }
        return results
    }

    /// Enough SQL for the tests: rows of a table, changes, `USE` and an error at the word `nope`.
    private func answer(_ text: String, limit: Int?) throws -> [ResultSet] {
        if let known = server.state.withLock({ $0.answers[text] }) {
            return known.map { set in
                var set = set
                if let limit, set.rows.count > limit { (set.rows, set.isTruncated) = (Array(set.rows.prefix(limit)), true) }
                return set
            }
        }
        let code = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("--") }.joined(separator: " ")
        let words = code.split { $0.isWhitespace || $0 == ";" }.map(String.init)
        if let error = text.range(of: "nope") {
            throw DBError.server(ServerError(message: "relation \"nope\" does not exist", code: "42P01", hint: "Check the name of the table.", position: text[..<error.lowerBound].utf16.count))
        }
        switch words.first?.uppercased() {
        case "USE":
            database = words.last ?? database
            return [ResultSet(commandTag: "OK", duration: .milliseconds(1))]
        case "SELECT":
            guard let from = words.firstIndex(where: { $0.uppercased() == "FROM" }), from + 1 < words.count else {
                return [ResultSet(columns: [ResultColumn(name: "?column?", typeName: "int4", kind: .integer)], rows: [[.int(1)]], commandTag: "SELECT 1", duration: .milliseconds(2))]
            }
            let table = try table(ObjectRef(schema: engine == .postgres || isOneDatabase ? "public" : nil, name: words[from + 1]))
            let rows = Array(table.rows.prefix(limit ?? .max))
            return [ResultSet(columns: table.structure.columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) }, rows: rows, commandTag: "SELECT \(rows.count)",
                              duration: .milliseconds(23), isTruncated: rows.count < table.rows.count)]
        case let verb: return [ResultSet(affectedRows: 3, commandTag: "\(verb ?? "") 3", duration: .milliseconds(5))]
        }
    }
    func cancel() {}
    func ping() {}
    func close() { isAlive = false }

    func listDatabases() async throws -> [String] {
        try await enter(.listDatabases)
        return isOneDatabase ? [] : server.state.withLock { $0.databases.keys.sorted() }
    }

    func useDatabase(_ name: String) async throws {
        try await enter(.useDatabase)
        guard server.state.withLock({ $0.databases[name] != nil }) else {
            if server.state.withLock(\.dropsAfterFailedChange) { isAlive = false }
            throw DBError.server(engine == .mysql ? ServerError(message: "Unknown database '\(name)'", code: "1049") : ServerError(message: "database \"\(name)\" does not exist", code: "3D000"))
        }
        database = name
    }

    func listSchemas() async throws -> [String] {
        try await enter(.listSchemas)
        return engine == .postgres || engine == .bigquery ? server.state.withLock(\.schemas) : []
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await enter(.listObjects)
        return server.state.withLock { ($0.databases[database ?? ""] ?? []).filter { schema == nil || $0.ref.schema == schema }.map { ObjectInfo(ref: $0.ref, estimatedRows: $0.rows.count) } }
    }

    func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        try await enter(.describe)
        return try table(object).structure
    }

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        server.state.withLock { $0.requests.append(request) }
        try await enter(.browse)
        let table = try table(request.object)
        if let documents = table.documents {
            let found: [Int] = if case .raw(let text) = request.filter { try table.matching(text) } else { try matching(request.filter, in: table).compactMap(table.rows.firstIndex) }
            // The columns are the fields of these documents, and not the ones of the others.
            let page = FakeTable.collection(found.dropFirst(request.offset).prefix(request.limit).map { documents[$0] })
            return ResultSet(columns: page.structure.columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) }, rows: page.rows, duration: .milliseconds(9), documents: page.documents)
        }
        var rows = try matching(request.filter, in: table)
        if let order = request.sort.first, let index = table.structure.columns.firstIndex(where: { $0.name == order.column }) {
            rows.sort {
                let result = ($0[index].displayText ?? "").compare($1[index].displayText ?? "", options: .numeric)
                return result == (order.ascending ? .orderedAscending : .orderedDescending)
            }
        }
        let page = rows.dropFirst(request.offset).prefix(request.limit), limit = server.state.withLock(\.largestAnswer) ?? .max, isCut = page.count > limit
        return ResultSet(columns: table.structure.columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) }, rows: Array(page.prefix(limit)), duration: .milliseconds(23),
                         isTruncated: isCut, notices: isCut ? ["The result was cut at 512 MB."] : [], rowsRead: server.state.withLock(\.rowsRead))
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await enter(.count)
        if let count = server.state.withLock(\.count) { return RowCount(value: count, isEstimate: false) }
        let table = try table(object)
        if case .raw(let text) = filter, table.documents != nil { return RowCount(value: try table.matching(text).count, isEstimate: false) }
        return RowCount(value: try matching(filter, in: table).count, isEstimate: false)
    }

    private func matching(_ filter: RowFilter, in table: FakeTable) throws -> [ResultRow] {
        switch filter {
        case .none: return table.rows
        case .raw(let text):
            guard !text.contains("(") || text.contains(")") else { throw DBError.syntax(message: "There is a “(” without its “)”.", position: nil) }
            return table.rows
        case .conditions(let conditions, _):
            return table.rows.filter { row in
                conditions.allSatisfy { condition in
                    guard let index = table.structure.columns.firstIndex(where: { $0.name == condition.column }) else { return false }
                    return condition.op == .isNull ? row[index].isNull : row[index].displayText == condition.value
                }
            }
        }
    }

    func preview(_ changes: ChangeSet) async throws -> [String] {
        try await enter(.preview)
        if engine == .mongodb { return try FakeTable.statements(for: changes) }
        return try SQLBuilder(dialect: engine == .mysql ? .mysql : .postgres).statements(for: changes)
    }

    func apply(_ changes: ChangeSet) async throws {
        try await enter(.apply)
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        let columns = try table(changes.object).structure.columns
        try server.state.withLock { [database = database ?? ""] state in
            if engine == .mongodb, let index = state.databases[database]?.firstIndex(where: { $0.ref == changes.object }) {
                try state.databases[database]?[index].apply(changes)
                return state.applied.append((database, changes))
            }
            guard let index = state.databases[database]?.firstIndex(where: { $0.ref == changes.object }), var rows = state.databases[database]?[index].rows else { return }
            for (position, change) in changes.changes.enumerated() {
                func find(_ identity: [String: DBValue]) throws -> Int {
                    let found = rows.indices.filter { matches(rows[$0], identity, columns) }
                    guard found.count == 1 else { throw DBError.conflict("Change \(position + 1) of \(changes.changes.count) matched \(found.count) rows instead of one. Nothing was saved.") }
                    return found[0]
                }
                switch change {
                case .insert(let values):
                    rows.append(columns.map { values[$0.name] ?? ($0.isGenerated ? .int(Int64(rows.count + 1)) : .null) })
                case .update(let identity, let values):
                    let row = try find(identity)
                    for (name, value) in values { if let column = columns.firstIndex(where: { $0.name == name }) { rows[row][column] = value } }
                case .delete(let identity): rows.remove(at: try find(identity))
                case .insertDocument, .replaceDocument: throw DBError.unsupported("There are no documents.")
                }
            }
            state.databases[database]?[index].rows = rows
            state.applied.append((database, changes))
        }
    }

    private nonisolated func matches(_ row: ResultRow, _ identity: [String: DBValue], _ columns: [ColumnInfo]) -> Bool {
        !identity.isEmpty && zip(columns, row).allSatisfy { column, value in identity[column.name].map { $0 == value } ?? true }
    }
}
