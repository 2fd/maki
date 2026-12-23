import DBCore
import DBLanguage
import Foundation
import Synchronization
import System

extension PostgresArchive {
    /// Everything that an archive has but its rows, as `pg_restore` writes it for a restore with the same options.
    struct Definitions: Sendable {
        let contents: ArchiveContents
        let script: TemporaryFile
        let statements: ArchiveStatements
        /// The tables that get rows, and the ones of them that the archive does not create, which are the first.
        let filled: [TableName], rowsAlone: [TableName]
        /// The ones that get rows and keep them in another server. `pg_dump --include-foreign-data`
        let remote: [TableName]

        private let rows: ArchiveRows
        private let reader: Reader
        /// The entries with something else than rows.
        private let list: TemporaryFile

        /// - Parameter options: What the restore leaves out or adds.
        init(of input: DumpReader, with tool: PostgresTools.Installed, in folder: String, options: [String] = []) async throws {
            let reader = Reader(input: input, tool: tool, folder: folder)
            // The choice of `pg_restore` itself would trust what each entry says about its own kind of content, and the archive decides that.
            let list = try TemporaryFile(in: folder, isNamed: true), rowList = try TemporaryFile(in: folder, isNamed: true)
            let contents = try await reader.readContents(definitions: list, rows: rowList)
            let rows = try ArchiveRows(of: input, contents)
            let script = try await reader.write(list, options)
            let statements = try script.read(ArchiveStatements.init)
            try await reader.write(rowList, ["--schema-only"]).read(statements.checkRows)
            try RestoreGate.check(rows, statements, in: folder)
            (self.reader, self.list, self.contents, self.rows, self.script, self.statements) = (reader, list, contents, rows, script, statements)
            // A partitioned table can get the rows of many entries.
            var known: Set<TableName> = []
            let filled = rows.entries.compactMap { known.insert($0.target).inserted ? $0.target : nil }
            let rowsAlone = filled.filter { !statements.newTables.contains($0) && !statements.foreignTables.contains($0) }, alone = Set(rowsAlone)
            self.rowsAlone = rowsAlone
            self.filled = rowsAlone + filled.filter { !alone.contains($0) }
            remote = filled.filter(statements.foreignTables.contains)
        }

        /// The tables that it can fill: the ones that somebody saw in the inspection, and no other.
        func filledTables(_ parents: TableParents) -> Set<TableName> {
            // Nobody but the server knows whether the rows of a partition go to another table for a good reason.
            rows.entries.reduce(into: statements.newTables) { tables, entry in
                if entry.target == entry.table || parents.of(entry.table).contains(entry.target) { tables.insert(entry.target) }
            }
        }

        /// A restore deletes what it has the definition of. The rows of the tables of an extension come after it, which creates them.
        var canReplace: Bool { rowsAlone.isEmpty || contents.hasExtensions }

        func warning(about triggers: InsertTriggers, _ parents: TableParents) -> String? {
            var tables = Set(rowsAlone)
            // The ones of a partition run for the rows that come through the whole table, and the ones of this one for the rows of a partition.
            tables.formUnion(rows.entries.filter { tables.contains($0.target) }.map(\.table))
            tables.formUnion(tables.flatMap(parents.of))
            return triggers.warning { schema, table, _ in tables.contains(TableName(schema: schema, name: table)) }
        }

        /// What it would run to replace what exists, if it does not delete something that it has.
        func oddDeletions() async throws -> [String] {
            try await reader.write(list, ["--clean", "--if-exists"]).read(statements.oddDeletions)
        }

        /// What it has of the database itself, which a restore into another one leaves out. Only the names of the settings, because the value
        /// of one can be a secret.
        func databaseWarning() async throws -> String? {
            var settings: [String] = []
            if !contents.databaseProperties.isEmpty {
                let list = try TemporaryFile(in: reader.folder, isNamed: true)
                try list.file.writeAll(contents.databaseProperties.map { "\($0)\n" }.joined().utf8)
                try await reader.write(list, ["--create"]).read { script in
                    var statements = try SQLScriptReader(script, dialect: .postgres)
                    while settings.count < 100, let item = try statements.next() {
                        if case .statement(let statement) = item, let name = statement.databaseSetting, !settings.contains(name) { settings.append(name) }
                    }
                }
            }
            return DatabaseExtras(settings: settings, hasComment: contents.hasDatabaseComment, hasPrivileges: contents.hasDatabasePrivileges).warning
        }
    }

    // MARK: Running the tool

    private struct Reader: Sendable {
        /// Longer than the definitions of any real database. An archive can grow a thousand times when it is written.
        private static let maximumScript = Int64(4) << 30

        let input: DumpReader
        let tool: PostgresTools.Installed
        let folder: String

        func readContents(definitions: TemporaryFile, rows: TemporaryFile) async throws -> ArchiveContents {
            let state = Mutex((contents: ArchiveContents(), failure: DBError?.none))
            // With what is of the database itself, which it does not tell otherwise.
            try await run(["--create", "--list"], output: .read { data in
                state.withLock { state in
                    state.contents.add(data)
                    let numbers = state.contents.takeNumbers()
                    do {
                        try definitions.file.writeAll(numbers.definitions)
                        try rows.file.writeAll(numbers.rows)
                    } catch {
                        state.failure = .file("The list of the archive could not be written.")
                    }
                }
            })
            let (contents, failure) = state.withLock { $0 }
            if let failure { throw failure }
            try contents.checkSize()
            return contents
        }

        /// Some entries of the archive, as SQL. It goes through a file without a name, because the archive decides how long it is.
        /// - Parameter list: Their numbers.
        func write(_ list: TemporaryFile, _ options: [String]) async throws -> TemporaryFile {
            defer { withExtendedLifetime(list) {} }
            let script = try TemporaryFile(in: folder)
            // Older ones write to the standard output if nobody says anything, and to a file with this name otherwise.
            try await run(options + ["--use-list=\(list.path)"] + (tool.release >= PostgresRelease(12) ? ["--file=-"] : []), output: .file(script.file), limitedBy: script.file)
            return script
        }

        private func run(_ arguments: [String], output: ToolProcess.Output, limitedBy file: FileDescriptor? = nil) async throws {
            guard lseek(input.file.rawValue, 0, SEEK_SET) == 0 else { throw DBError.file("The file could not be read.") }
            let log = Mutex(ToolLog())
            let process = try ToolProcess(tool.path, ["--format=custom"] + arguments, input: input.file, output: output) { data in log.withLock { $0.add(data) } }
            let guardian = Task {
                while let file {
                    try await Task.sleep(for: .milliseconds(200))
                    if file.size > Self.maximumScript { process.stop() }
                }
            }
            let exit = await process.finish()
            guardian.cancel()
            if Task.isCancelled { throw DBError.cancelled }
            if let file, file.size > Self.maximumScript { throw DBError.unsupported("The definitions of the archive are too long.") }
            guard !exit.isClean else { return }
            throw log.withLock { log in
                log.finish()
                return PostgresArchive.problem(log.failure, with: tool)
            }
        }
    }

    /// Why the tool did not read the archive.
    private static func problem(_ reason: String?, with tool: PostgresTools.Installed) -> DBError {
        guard let reason else { return .file("pg_restore could not read the archive, and gave no reason.") }
        if let newer = newerFormat(reason, tool) { return newer }
        return .file("pg_restore could not read the archive: \(reason.asSentence)")
    }

    /// `nil` if the problem is another one.
    static func newerFormat(_ reason: String, _ tool: PostgresTools.Installed) -> DBError? {
        guard reason.contains("unsupported version"), reason.contains("file header") else { return nil }
        return .unsupported("The archive was written by a pg_dump newer than \(tool.version), the version of pg_restore on this Mac. Install a newer PostgreSQL.")
    }
}
