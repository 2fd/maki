import DBCore
import Foundation

/// Writes a database as SQL: tables with their rows, then what acts on them, so that a restore finds each thing that it needs.
struct DatabaseDumper {
    private let request: DumpRequest
    private let database: String
    private let serverVersion: String
    private let output: DumpWriter
    private let progress: DumpProgressHandler
    private let session: MySQLSession
    private let source: DumpSource
    private var script: DumpScript

    private var warnings = WarningList()
    private var completed = 0
    private var total = 0
    private var rows = 0
    /// Of the tables of the database, before the snapshot.
    private var creationTimes: [[UInt8]: String] = [:]
    private var largestStatement = 0
    // Names for the warnings.
    private var unreadable: [String] = []
    private var untrusted: [String] = []
    private var withRows: [String] = []
    private var withoutRows: [String] = []
    private var external: [String] = []
    private var broken: [String] = []
    private var tablespaces: [String] = []
    private var otherCollation: [String] = []

    /// The most that `mysql` and MariaDB take without being told.
    private static let usualPacketLimit = 16 << 20
    /// Their rows are in other tables, files or servers. `mysqldump` and `mariadb-dump` leave them out too.
    private static let externalEngines: Set = ["CONNECT", "FEDERATED", "MRG_ISAM", "MRG_MYISAM", "OQGRAPH", "SPHINX", "SPIDER", "VP"]

    private var hasStructure: Bool { request.content != .dataOnly }
    private var hasRows: Bool { request.content != .structureOnly }

    init(_ request: DumpRequest, database: String, session: MySQLSession, serverVersion: String, isMariaDB: Bool, output: DumpWriter,
         progress: @escaping DumpProgressHandler) {
        self.request = request
        self.database = database
        self.serverVersion = serverVersion
        self.output = output
        self.progress = progress
        self.session = session
        source = DumpSource(session: session, database: database, isMariaDB: isMariaDB)
        script = DumpScript(output: output)
    }

    mutating func run() async throws -> DumpReport {
        progress(DumpProgress(current: "Reading the definitions"))
        let isOneInstant = try await startTransaction()
        let plan = try await DumpPlan(request, database: database, source: source)
        plan.warnings.forEach { warnings.append($0) }
        total = plan.count
        if hasRows { try await warnAboutEngines(of: plan.tables, isOneInstant: isOneInstant) }

        let defaults = hasStructure ? try await session.databaseDefaults() : nil
        let accounts = "Views, triggers, routines and events keep the account that defined them (DEFINER)."
        try script.begin(database: database, serverVersion: serverVersion, notes: hasStructure ? [defaults?.note, accounts].compactMap(\.self) : [])
        for sequence in plan.sequences { try await copySequence(sequence.name) }
        for table in plan.tables { try await copyTable(table) }
        let views = try await writeStandIns(for: plan.views)
        for code in plan.code { try await copyCode(code, databaseCollation: defaults?.collation) }
        for view in views {
            report(view.name)
            try script.definition(view)
            completed += 1
        }
        // Last, because the server can run them as soon as they exist.
        for event in plan.events { try await copyCode(event, databaseCollation: defaults?.collation) }
        if isOneInstant { try await warnAboutReplacedTables() }
        try script.end()

        report(nil)
        addWarnings()
        return DumpReport(objects: completed, items: rows, bytes: output.bytes, warnings: warnings.all)
    }

    private func report(_ current: String?) {
        progress(DumpProgress(current: current, completedObjects: completed, totalObjects: total, bytes: output.bytes))
    }

    // MARK: Transaction

    /// - Returns: Whether everything that it reads is of the same instant.
    private mutating func startTransaction() async throws -> Bool {
        // Values and definitions come out in one way, whatever the settings of the server.
        _ = try await source.query("SET SESSION time_zone = '\(DumpScript.timeZone)'")
        _ = try await source.query("SET SESSION sql_mode = ''")
        try await source.attempt("SET SESSION sql_quote_show_create = 1")
        // A server can have a limit for everybody, and it cuts the results without a word.
        try await source.attempt("SET SESSION sql_select_limit = 18446744073709551615")
        try await session.liftTimeLimits()
        guard try await source.attempt("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ") != nil else { return false }
        if hasRows {
            // MySQL 8 keeps these answers for a day, also the times.
            try await source.attempt("SET SESSION information_schema_stats_expiry = 0")
            creationTimes = try await source.creationTimes()
        }
        for modifiers in ["WITH CONSISTENT SNAPSHOT, READ ONLY", "WITH CONSISTENT SNAPSHOT"] {
            // The server ignores the words with a warning when it cannot do it.
            guard let result = try await source.attempt("START TRANSACTION \(modifiers)") else { continue }
            return await session.serverStatus.contains(.inTransaction) && result.warningCount == 0
        }
        return false
    }

    /// What `body` reads, or `nil` when it cannot be in the copy, which then goes to the list of `reason` for the warnings. Only for what
    /// nobody asked for by its name: that is an error.
    private mutating func read<Value: Sendable>(
        _ name: String, isChosen: Bool, orAddTo reason: WritableKeyPath<Self, [String]>, _ body: () async throws -> Value?
    ) async throws -> Value? {
        do {
            if let value = try await body() { return value }
            self[keyPath: reason].append(name)
        } catch let error as UntrustedDefinition {
            guard !isChosen else {
                throw DBError.protocolViolation("“\(name)” could not be copied: the definition that the server gives is not one valid "
                    + "\(error.kind.rawValue) statement.")
            }
            untrusted.append(name)
        } catch DBError.server(var error) {
            guard isChosen || !ServerErrorCode.forbidden.contains(error.code ?? "") else {
                self[keyPath: reason].append(name)
                return nil
            }
            error.message = "“\(name)” could not be copied. \(error.message)"
            let failure = DBError.server(error)
            throw error.code == ServerErrorCode.changedDefinition ? failure.adding("Somebody changed the table during the copy. Try again.") : failure
        }
        return nil
    }

    private var isChosen: Bool { request.objects != nil }

    // MARK: Tables

    private mutating func copyTable(_ table: DumpSource.Relation) async throws {
        report(table.name)
        // The server does not let anybody alter a table that the transaction used, until it goes back to a point before that.
        let canGoBack = try await source.attempt("SAVEPOINT dump") != nil
        let source = source
        // Also for the rows alone, because it tells whether the server hides some column.
        let definition = try await read(table.name, isChosen: isChosen, orAddTo: \.unreadable) { try await source.definition(of: .table, table.name) }
        guard let definition else { return }
        if hasStructure {
            try script.definition(definition)
            if definition.usesTablespace { tablespaces.append(table.name) }
        }
        if hasRows { try await copyRows(of: table, columnCount: definition.columnCount) }
        if canGoBack { try await source.attempt("ROLLBACK TO SAVEPOINT dump") }
        completed += 1
    }

    private mutating func copyRows(of table: DumpSource.Relation, columnCount: Int) async throws {
        guard !Self.externalEngines.contains(table.engine?.uppercased() ?? "") else { return external.append(table.name) }
        let name = table.name, source = source, session = session, output = output, progress = progress
        let base = DumpProgress(current: name, completedObjects: completed, totalObjects: total)
        try script.title("Rows of table \(SQLDialect.mysql.quotedIdentifier(name))")
        let count = try await read(name, isChosen: isChosen, orAddTo: \.withoutRows) { () -> (rows: Int, largestStatement: Int)? in
            let columns = try await source.columns(of: name)
            guard columns.count >= columnCount else {
                throw DBError.server(ServerError(message: "This user cannot read all its columns.", code: ServerErrorCode.forbiddenColumn))
            }
            let stored = columns.filter { !$0.isGenerated }
            let writer = InsertWriter(table: name, columns: stored, output: output) { rows in
                var now = base
                now.current = "\(name), \(counted(rows, "row"))"
                now.bytes = output.bytes
                progress(now)
            }
            // When the server computes all the columns, how many rows there are is still something to copy.
            let list = stored.isEmpty ? "NULL" : stored.map(\.expression).joined(separator: ", ")
            do {
                try await session.stream("SELECT \(list) FROM \(SQLDialect.mysql.quotedIdentifier(name))", rowLimit: session.tuning.dumpedRow, into: writer)
            } catch let row as OversizedRow {
                throw DBError.unsupported("A row of “\(name)” takes \(Self.size(row.byteCount)), and the limit is \(Self.size(row.limit)). "
                    + "Copy the other tables without it.")
            }
            try writer.finish()
            return (writer.rows, writer.largestStatement)
        }
        guard let count else { return }
        withRows.append(name)
        rows += count.rows
        largestStatement = max(largestStatement, count.largestStatement)
    }

    /// MariaDB only.
    private mutating func copySequence(_ name: String) async throws {
        report(name)
        let quoted = SQLDialect.mysql.quotedIdentifier(name), source = source
        if hasStructure {
            let definition = try await read(name, isChosen: isChosen, orAddTo: \.unreadable) { try await source.definition(of: .sequence, name) }
            guard let definition else { return }
            try script.definition(definition)
        }
        if hasRows {
            // The first number that no connection has reserved. What the ones that did not use theirs lose is what a restart would lose.
            let state = try await read(name, isChosen: isChosen, orAddTo: \.withoutRows) { () -> [Int64]? in
                let row = try await source.query("SELECT next_not_cached_value, cycle_count FROM \(quoted)").rows.first
                let numbers = row?.compactMap { $0.text.flatMap(Int64.init) } ?? []
                return numbers.count == 2 ? numbers : nil
            }
            if let state { try script.statement("SELECT SETVAL(\(quoted), \(state[0]), 0, \(state[1]))") }
        }
        completed += 1
    }

    // MARK: Views and code

    /// A view with the columns of each one, so that the definitions, which come later, find all the views that they use in any order.
    ///
    /// Returns those definitions: once there is a stand-in, the real view cannot be missing.
    private mutating func writeStandIns(for views: [DumpSource.Relation]) async throws -> [ObjectDefinition] {
        guard !views.isEmpty else { return [] }
        let source = source
        var definitions: [ObjectDefinition] = []
        try script.title("Stand-ins for the views, because a view can use others")
        for view in views.map(\.name) {
            report(view)
            do {
                let found = try await read(view, isChosen: isChosen, orAddTo: \.unreadable) { () -> (definition: ObjectDefinition, columns: [DumpSource.Column])? in
                    let columns = try await source.columns(of: view)
                    guard !columns.isEmpty, let definition = try await source.definition(of: .view, view) else { return nil }
                    return (definition, columns)
                }
                guard let found else { continue }
                let quoted = SQLDialect.mysql.quotedIdentifier
                try script.statement("CREATE VIEW \(quoted(view)) AS SELECT \(found.columns.map { "1 AS \(quoted($0.name))" }.joined(separator: ", "))")
                definitions.append(found.definition.replacingExisting)
            } catch DBError.server(let error) where !isChosen && ServerErrorCode.unusableView.contains(error.code ?? "") {
                broken.append(view)
            }
        }
        return definitions
    }

    private mutating func copyCode(_ code: DumpSource.Code, databaseCollation: String?) async throws {
        report(code.name)
        let source = source
        let definition = try await read(code.name, isChosen: false, orAddTo: \.unreadable) { try await source.definition(of: code.kind, code.name) }
        guard let definition else { return }
        try script.definition(definition)
        if let databaseCollation, let own = definition.databaseCollation, own != databaseCollation { otherCollation.append(code.name) }
        completed += 1
    }

    // MARK: Warnings

    private static func size(_ byteCount: Int) -> String { Int64(byteCount).formatted(.byteCount(style: .memory).locale(Locale(identifier: "en_US"))) }

    private mutating func warnAboutEngines(of tables: [DumpSource.Relation], isOneInstant: Bool) async throws {
        let copied = tables.filter { !Self.externalEngines.contains($0.engine?.uppercased() ?? "") }
        let versioned = copied.filter(\.isVersioned)
        if !versioned.isEmpty {
            warnings.append("The copy has the current rows of \(quotedList(versioned.map(\.name))), and not the history of changes that MariaDB keeps of them.")
        }
        let engines = try await source.transactionalEngines()
        guard isOneInstant, let engines else {
            if !copied.isEmpty {
                warnings.append("The copy is not of one instant: this server cannot give one. Changes that were made meanwhile may be in some tables and not in others.")
            }
            return
        }
        // Nothing can change in a table that keeps no rows, and the engine of the cluster has transactions, but no snapshots.
        let consistent = engines.union(["BLACKHOLE"]).subtracting(["NDB", "NDBCLUSTER"])
        let others = copied.filter { !consistent.contains($0.engine?.uppercased() ?? "") }
        if !others.isEmpty {
            let names = quotedList(others.map { "\($0.name)" + ($0.engine.map { " (\($0))" } ?? "") })
            warnings.append("Not all the copy is of one instant. These tables have an engine without transactions or snapshots, "
                + "so they may have later changes than the rest: \(names).")
        }
    }

    /// A table can take the place of another one before the copy gets to it: online migrations fill a new table and swap the names. If the
    /// new one was there before the snapshot, the server gives only the rows that it had by then, without an error.
    ///
    /// This ends the snapshot, because a server can answer from it. Locking the tables from the start would be exact, but a migration that
    /// waits for the lock stops the application too.
    private mutating func warnAboutReplacedTables() async throws {
        guard !withRows.isEmpty else { return }
        _ = try await source.query("ROLLBACK")
        let now = try await source.creationTimes()
        var replaced: [String] = [], unknown: [String] = []
        for name in withRows {
            let before = creationTimes[Array(name.utf8)], after = now[Array(name.utf8)]
            if before != after { replaced.append(name) } else if before == nil { unknown.append(name) }
        }
        if !replaced.isEmpty {
            warnings.append("Somebody replaced, altered or dropped \(quotedList(replaced)) during the copy, so some of their rows may be missing in it. "
                + "Make the copy again.")
        }
        if !unknown.isEmpty {
            warnings.append("The server does not say when it created \(quotedList(unknown)), so this app cannot tell whether somebody replaced them during the copy. "
                + "In that case, some of their rows may be missing in it.")
        }
    }

    private mutating func addWarnings() {
        if !unreadable.isEmpty { warnings.append("Not in the copy, because this user cannot read how they are defined: \(quotedList(unreadable)).") }
        if !untrusted.isEmpty {
            warnings.append("Not in the copy, because what the server gives as their definition is not one valid statement: \(quotedList(untrusted)).")
        }
        if !withoutRows.isEmpty { warnings.append("The copy does not have the rows of \(quotedList(withoutRows)): this user cannot read them.") }
        if !external.isEmpty { warnings.append("The copy does not have the rows of \(quotedList(external)): they are in other tables or servers.") }
        if !broken.isEmpty {
            warnings.append("Not in the copy, because these views use something that is gone, or the account that defined them is gone or cannot read it: "
                + "\(quotedList(broken)).")
        }
        if !tablespaces.isEmpty {
            warnings.append("To restore \(quotedList(tablespaces)), the server needs a tablespace with the same name. Tablespaces are not in the copy.")
        }
        if !otherCollation.isEmpty {
            warnings.append("\(quotedList(otherCollation)) used another default collation, because the one of the database changed later. "
                + "Once restored, they use the one of the database.")
        }
        if largestStatement > Self.usualPacketLimit {
            warnings.append("The copy has a row that takes \(Self.size(largestStatement)) as SQL. The server that restores it, and mysql if you use it, "
                + "need a max_allowed_packet of at least \(largestStatement >> 20 + 1) MB.")
        }
    }
}
