import DBCore
import Darwin
import Foundation
import SQLite3
import System

/// Copies in a database file or in SQL (DMP-14, DMP-15).
extension SQLiteSession: DumpingSession {
    func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try checkIsNotDatabase(output.file)
        isCopying = true
        defer { isCopying = false }
        switch request.format {
        case .sqliteDatabase: return try await dumpDatabase(request, to: output, progress: progress)
        case .sql: return try await dumpScript(request, to: output, progress: progress)
        case .postgresCustom, .mongoArchive, .redisKeys: throw DBError.unsupported("A SQLite file is copied to a database file or to SQL.")
        }
    }

    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard !isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        if let engine = inspection.engine, engine != .sqlite { throw DBError.unsupported("The file is for \(engine.displayName), not for SQLite.") }
        try checkIsNotDatabase(input.file)
        isCopying = true
        defer { isCopying = false }
        return try await perform { handle in
            guard !handle.isInTransaction else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back before a restore.") }
            switch inspection.format {
            case .sqliteDatabase:
                return try DatabaseRestorer(input, into: handle, options: options, patience: tuning.patience, folder: try PrivateFolder(in: tuning.temporaryFolder),
                                            progress: progress).run()
            case .sql:
                var restorer = ScriptRestorer(input, into: handle, totalObjects: inspection.objects.count, options: options, progress: progress)
                return try restorer.run()
            case .postgresCustom, .mongoArchive, .redisKeys: throw DBError.unsupported("Only a database file or an SQL file can be restored in SQLite.")
            }
        }
    }

    /// A descriptor can be of the very file that is open here, whatever name it came with.
    private func checkIsNotDatabase(_ file: FileDescriptor) throws {
        var status = stat()
        guard fstat(file.rawValue, &status) == 0 else { throw DBError.file("The file is not open.") }
        let database = try findFile()
        let isPart = [database.log, database.logIndex, database.journal].contains { path in
            var other = stat()
            return stat(path, &other) == 0 && DatabaseFile.Identity(other) == DatabaseFile.Identity(status)
        }
        guard !isPart, database.identity != DatabaseFile.Identity(status) else { throw DBError.file("The file is the database itself. Choose another one.") }
    }

    // MARK: SQL

    /// The rows are as large as a restore can take, whoever asks for the copy: no statement of an agent runs in the session of a dump.
    private static let longestValue = Int32(SQLiteScriptDumper.statementLimit)

    private func dumpScript(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        do {
            // It stays open until the end, so the copy is of one instant. In a file without WAL, whoever writes waits meanwhile.
            try await perform { handle in
                guard !handle.isInTransaction else { throw DBError.unsupported("This session has an open transaction. Commit it or roll it back before making a copy.") }
                sqlite3_limit(handle.pointer, SQLITE_LIMIT_LENGTH, Self.longestValue)
                try openSnapshot(handle)
            }
            var dumper = SQLiteScriptDumper(request, from: self, to: output, progress: progress)
            var report = try await dumper.run()
            report.warnings += try await perform { try notCopiedSettings($0, request) }
            closeSnapshot()
            return report
        } catch {
            closeSnapshot()
            throw error
        }
    }

    /// `sqlite3 .dump` does not write them either.
    private func notCopiedSettings(_ handle: SQLiteHandle, _ request: DumpRequest) throws -> [String] {
        guard request.objects == nil, request.content != .dataOnly else { return [] }
        var warnings: [String] = []
        for name in ["user_version", "application_id"] {
            guard let value = try handle.text("PRAGMA main.\(name)"), value != "0" else { continue }
            warnings.append("The database has \(name) = \(value), which its app may use, and an SQL file does not keep it. A database file does.")
        }
        return warnings
    }

    // MARK: Database file

    private func dumpDatabase(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.content != .dataOnly else { throw DBError.unsupported("A database file always has the structure of its tables. Copy only the data to an SQL file.") }
        progress(DumpProgress(current: "Reading the definitions"))
        // Before the long part, a mistake in the names is known.
        let catalog = catalog, listed = Set(try await catalog.relations().filter(catalog.isListed).map(\.name.folded))
        let chosen = try request.objects.map { try DumpedSchema.choose($0, of: listed) }
        let source = try findFile()
        return try await perform { _ in
            try DatabaseCopier(chosen, hasRows: request.content != .structureOnly, file: source, isImmutable: file.isImmutable, interruption: interruption,
                               folder: try PrivateFolder(in: tuning.temporaryFolder), output: output, progress: progress).run()
        }
    }
}

extension SQLiteSession: SQLiteDumpSource {
    func rows(of query: SQLiteRowQuery, _ body: SQLiteRowReader) async throws {
        try await perform { handle in
            try reading(handle) {
                var end = 0
                guard let statement = try handle.prepare(try SQLText(query.values), from: 0, end: &end) else { return }
                let indices = 0..<(statement.columnCount - (query.givesNumbers ? 1 : 0))
                while try handle.step(statement) {
                    let row = Row(statement: statement.pointer)
                    // Before making a text of twice its size.
                    try SQLiteScriptDumper.check(size: 2 * indices.reduce(0) { $0 + row.size($1) }, of: query)
                    try body(indices.map(row.literal), query.givesNumbers ? row.literal(indices.upperBound) : nil)
                }
            }
        }
    }
}

extension Row {
    func literal(_ index: Int) -> String {
        switch storage(index) {
        case .null: "NULL"
        case .integer: String(integer(index))
        case .real: SQLiteLiteral.text(real(index))
        case .text: withText(index) { bytes in
            String(validating: bytes, as: UTF8.self).map { SQLiteLiteral.text($0) } ?? SQLiteLiteral.text(encoded: Data(bytes))
        }
        case .blob: SQLiteLiteral.text(.bytes(blob(index)))
        }
    }
}
