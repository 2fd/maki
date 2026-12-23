import Darwin
import DBCore
import DBLanguage
import Foundation
import System

/// Dumps with `pg_dump` (D10) and restores with `pg_restore`, or by itself when the file is SQL (DMP-10).
extension PostgresSession: DumpingSession {
    public func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard DumpFormat.supported(by: .postgres).contains(request.format) else {
            throw DBError.unsupported("PostgreSQL databases are copied to an archive of pg_dump or to SQL.")
        }
        guard request.objects?.isEmpty != true else { throw DBError.unsupported("Choose at least one table.") }
        return try await perform { try await $0.dumpDatabase(request, to: output, progress) }
    }

    public func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                        progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard DumpFormat.supported(by: .postgres).contains(inspection.format), inspection.engine ?? .postgres == .postgres else {
            throw DBError.unsupported("This is not a dump of PostgreSQL.")
        }
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        return try await perform { session in
            inspection.format == .sql
                ? try await session.restoreScript(inspection, from: input, options: options, progress)
                : try await session.restoreArchive(inspection, from: input, options: options, progress)
        }
    }

    // MARK: Dump

    private func dumpDatabase(_ request: DumpRequest, to output: DumpWriter, _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard server.family == .postgres else {
            throw DBError.unsupported("pg_dump only copies PostgreSQL. For \(server.info.product), use the backups of the service.")
        }
        let connection = try await readyForDump()
        let tools = tools, release = connection.release
        let tool = try await work { try await tools.find(.dump, for: release) }
        let plan = try await plan(request, on: connection)
        try output.flush()
        let start = output.file.size
        try await makeReadOnly(connection)
        let leftOut = request.objects == nil ? try await tablesOfExtensions(on: connection) : []

        let isStructureOnly = request.content == .structureOnly, file = output.file
        let job = ToolJob(tool: tool, arguments: plan.arguments, output: file) { log, _ in
            progress(DumpProgress(current: log.current, completedObjects: isStructureOnly ? log.relations : max(0, log.tables - 1),
                                  totalObjects: isStructureOnly ? nil : plan.tables, bytes: file.size - start))
        }
        let (log, ending) = try await run(job, on: connection)
        guard ending.exit.isClean, ending.wasServed else { throw failure(of: job, log, ending) }
        let bytes = file.size - start
        guard bytes > 0 else { throw DBError.file("\(tool.name) said that it had finished, but the file has nothing.") }
        let report = DumpReport(objects: request.content == .dataOnly ? log.tables : plan.relations, items: isStructureOnly ? nil : ending.rows,
                                bytes: bytes, warnings: plan.warnings + leftOut + log.warnings)
        progress(DumpProgress(current: log.current, completedObjects: report.objects, totalObjects: report.objects, bytes: report.bytes))
        return report
    }

    /// The transaction of `pg_dump` already is read-only. This covers everything else that it does (DMP-3).
    private func makeReadOnly(_ connection: PostgresConnection) async throws {
        let results = try await run("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY; SHOW default_transaction_read_only", on: connection)
        guard results.last?.rows == [[.text("on")]] else {
            throw DBError.unsupported("The server does not enforce read-only transactions, so nothing was run.")
        }
    }

    private struct DumpPlan: Sendable {
        var arguments: [String]
        var relations = 0
        /// The ones with rows.
        var tables = 0
        var warnings = ["Roles, tablespaces and other databases are not in the dump, because pg_dump copies one database."]
    }

    private func plan(_ request: DumpRequest, on connection: PostgresConnection) async throws -> DumpPlan {
        var plan = DumpPlan(arguments: ["--format=\(request.format == .sql ? "plain" : "custom")"])
        switch request.content {
        case .structureAndData: break
        case .structureOnly: plan.arguments.append("--schema-only")
        case .dataOnly: plan.arguments.append("--data-only")
        }
        // The session asks for UTF-8. With this encoding the server knows nothing about its text, and some of it can be something else.
        if connection.parameters["server_encoding"] == "SQL_ASCII" { plan.arguments.append("--encoding=SQL_ASCII") }
        var foreignTables = 0
        if let objects = request.objects {
            let rows = try await run(try queries.dumpSelection(objects), on: connection).first?.rows.map(CatalogRow.init) ?? []
            try Self.checkExistence(of: objects, in: rows)
            plan.warnings += try Self.checkExtensions(rows, request.content)
            plan.arguments.append("--strict-names")
            plan.arguments += rows.map { "--table=" + SQLDialect.postgres.quotedName(of: ObjectRef(schema: $0.text(0), name: $0.text(1) ?? "")) }
            // The system has a limit for all of them together, a bit higher.
            guard plan.arguments.reduce(0, { $0 + $1.utf8.count + 16 }) < 900_000 else {
                throw DBError.unsupported("There are too many tables in the selection. Copy the whole database instead.")
            }
            (plan.relations, plan.tables) = (rows.count, rows.count { $0.text(2) == "r" })
            foreignTables = rows.count { $0.text(2) == "f" }
            plan.warnings += Self.warnings(about: rows, request.content)
            if request.content != .structureOnly,
               try await run(CatalogQueries.hasLargeObjects, on: connection).first?.rows == [[.bool(true)]] {
                plan.warnings.append("The large objects of the database are not in the dump, because pg_dump leaves them out when tables are chosen.")
            }
        } else {
            let row = CatalogRow(values: try await run(queries.dumpTotals, on: connection).first?.rows.first ?? [])
            (plan.relations, plan.tables, foreignTables) = (row.integer(0) ?? 0, row.integer(1) ?? 0, row.integer(2) ?? 0)
            let own = CatalogRow(values: try await run(CatalogQueries.databaseExtras, on: connection).first?.rows.first ?? [])
            let extras = DatabaseExtras(settings: own.text(0)?.split(separator: "\n").map(String.init) ?? [], hasComment: own.flag(1), hasPrivileges: own.flag(2))
            if let warning = extras.warning { plan.warnings.append(warning) }
        }
        if foreignTables > 0, request.content != .structureOnly {
            plan.warnings.append("The rows of \(foreignTables) foreign table\(foreignTables == 1 ? " are" : "s are") not in the dump, because they are in other servers.")
        }
        return plan
    }

    /// What is in the dump of some tables, and what is not.
    private static func warnings(about rows: [CatalogRow], _ content: DumpContent) -> [String] {
        guard content == .dataOnly else {
            return ["""
                Only the chosen tables and views are in the dump. What they use is not: schemas, types, functions, sequences, extensions and other tables.
                """]
        }
        let views = rows.filter { $0.text(2) == "v" || $0.text(2) == "m" }.map(name)
        return ["Only the rows of the chosen tables are in the dump."]
            + (views.isEmpty ? [] : ["Not in the dump, because pg_dump does not copy the rows of a view: \(views.listed())."])
    }

    /// What belongs to an extension is created by it, so `pg_dump` leaves it out even if somebody chooses it, and says nothing. The exception
    /// are the rows of the tables that an extension keeps for the user.
    /// - Returns: What to say about these.
    private static func checkExtensions(_ rows: [CatalogRow], _ content: DumpContent) throws(DBError) -> [String] {
        let members = rows.filter { $0.text(3) != nil }
        if let lost = members.first(where: { !$0.flag(4) || content == .structureOnly }) {
            throw .unsupported("""
                “\(name(lost))” belongs to the extension “\((lost.text(3) ?? "").forDisplay(limit: 64))”, and pg_dump leaves out what an extension creates\
                \(lost.flag(4) ? ", except its rows" : ""). Take it out of the selection.
                """)
        }
        guard !members.isEmpty else { return [] }
        return ["""
            Of \(members.map(name).listed()), only the rows that the extension does not create by itself are in the dump, because the rest belongs to the extension.
            """]
    }

    private static func name(_ row: CatalogRow) -> String { "\(row.text(0) ?? "").\(row.text(1) ?? "")".forDisplay(limit: 160) }

    /// The ones that have rows and that `pg_dump` leaves out, because they belong to an extension that did not ask for them.
    private func tablesOfExtensions(on connection: PostgresConnection) async throws -> [String] {
        let tables = try await run(CatalogQueries.tablesOfExtensions, on: connection).first?.rows.map(CatalogRow.init) ?? []
        var names: [String] = []
        for start in stride(from: 0, to: tables.count, by: 100) {
            let part = Array(tables[start...].prefix(100))
            do {
                let filled = try await run(CatalogQueries.filled(part.map { ObjectRef(schema: $0.text(0), name: $0.text(1) ?? "") }), on: connection).first?.rows ?? []
                names += filled.compactMap { CatalogRow(values: $0).integer(0) }.filter(part.indices.contains).map { Self.name(part[$0]) }
            } catch DBError.server {
                // For example, this user cannot read one of them. They take space, so they probably have rows.
                names += part.map(Self.name)
            }
        }
        guard !names.isEmpty else { return [] }
        return ["These tables have rows and belong to an extension, so pg_dump leaves out their rows and their definition: \(names.listed())."]
    }

    private static func checkExistence(of objects: [ObjectRef], in rows: [CatalogRow]) throws {
        let names = Set(rows.compactMap { $0.text(1) }), qualified = Set(rows.map { [$0.text(0), $0.text(1)] })
        for object in objects where object.schema.map({ !qualified.contains([$0, object.name]) }) ?? !names.contains(object.name) {
            throw DBError.unsupported("“\(object.qualifiedName)” does not exist.")
        }
    }

    // MARK: Restore of an archive

    private func restoreArchive(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                                _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let format = try PostgresArchive.Format(of: input)
        let connection = try await readyForDump()
        let tools = tools, release = connection.release
        let choices = (options.replacesExisting ? ["--clean", "--if-exists"] : []) + (options.skipsOwnership ? ["--no-owner", "--no-privileges"] : [])
        // Again, although somebody already read the file: what can run must not depend on that.
        let (tool, archive) = try await work {
            let tool = try await format.findRestorer(in: tools, for: release)
            do {
                return (tool, try await PostgresArchive.Definitions(of: input, with: tool, in: tools.temporaryFolder, options: choices))
            } catch DBError.unsupported(let reason) {
                throw DBError.unsupported("\(reason) Nothing was restored.")
            }
        }
        guard !options.replacesExisting || archive.canReplace else {
            throw DBError.unsupported("""
                The archive has the rows of \(archive.rowsAlone.lazy.map(\.text).listed()) without the definition, so it cannot replace what exists: the rows \
                would be added to the ones that the database already has. Restore it without that option, or empty the tables first. Nothing was restored.
                """)
        }
        let (triggers, parents) = archive.rowsAlone.isEmpty
            ? (InsertTriggers(), TableParents()) : (try await insertTriggers(on: connection), try await tableParents(on: connection))
        let gate = try RestoreGate(statements: archive.statements, tables: archive.filledTables(parents), folder: tools.temporaryFolder)
        let extras = try await work { try await archive.databaseWarning() }

        // The tool shares the position of the file, which also says how much it has read.
        guard lseek(input.file.rawValue, 0, SEEK_SET) == 0 else { throw DBError.file("The file could not be read.") }
        let arguments = ["--format=custom", "--single-transaction", "--exit-on-error"] + choices
        let total = inspection.objects.isEmpty ? nil : inspection.objects.count
        let job = ToolJob(tool: tool, arguments: arguments, input: input.file, rules: .init(missingSettings: server.missingSettings, gate: gate)) { log, _ in
            progress(DumpProgress(current: log.current, completedObjects: max(log.relations, log.tables), totalObjects: total,
                                  bytes: min(max(0, lseek(input.file.rawValue, 0, SEEK_CUR)), input.size), totalBytes: input.size))
        }
        let (log, ending) = try await run(job, on: connection)
        // Everything can be in place although the tool did not end well, for example if it was cancelled too late.
        guard ending.commit == .confirmed, ending.wasServed else { throw failure(of: job, log, ending, from: inspection) }
        let report = DumpReport(objects: max(log.relations, log.tables), items: ending.rows, bytes: input.size,
                                warnings: log.warnings + (options.skipsOwnership ? [Self.ownershipWarning] : []) + [extras, archive.warning(about: triggers, parents)].compactMap { $0 })
        progress(DumpProgress(current: log.current, completedObjects: report.objects, totalObjects: report.objects, bytes: input.size, totalBytes: input.size))
        return report
    }

    static let ownershipWarning = "Owners and privileges were not restored."

    // MARK: Before and after

    func readyForDump() async throws -> PostgresConnection {
        let connection = try await ready()
        guard connection.transaction == .idle else { throw DBError.unsupported("There is an open transaction. Commit it or roll it back first.") }
        if let pooler = try await findPooler(on: connection) { throw DBError.unsupported(pooler.refusal) }
        return connection
    }

    /// Leaves the connection as it was when it opened. Through a pooler, the next one to use it can be another client.
    func reset(_ connection: PostgresConnection) async {
        if connection.transaction != .idle { await rollBack(connection) }
        let limit = Watchdog(.seconds(10), closing: connection.stream)
        defer { withExtendedLifetime(limit) {} }
        guard connection.isOpen, (try? await run("DISCARD ALL", on: connection, interruptibility: .none)) != nil else { return connection.abandonTransaction() }
    }
}

extension PostgresConnection {
    /// `nil` if the server does not say its version.
    var release: PostgresRelease? { serverVersion.flatMap { PostgresRelease($0) } }

    /// The encoding of the client now, if statements of a file could hide in it.
    var unreadableEncoding: String? { parameters["client_encoding"].flatMap { PostgresEncoding.keepsQuotes($0) ? nil : $0 } }
}

extension ServerIdentity {
    /// Settings that newer tools write in every dump, and that this server does not have. They only ask for what it already does.
    var missingSettings: Set<String> {
        Set([("transaction_timeout", 17), ("default_table_access_method", 12)].filter { major < $0.1 }.map(\.0))
    }
}

extension FileDescriptor {
    /// Zero if it is not a regular file.
    var size: Int64 {
        var status = Darwin.stat()
        return Darwin.fstat(rawValue, &status) == 0 && status.st_mode & S_IFMT == S_IFREG ? status.st_size : 0
    }
}
