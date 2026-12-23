import DBCore
import DBLanguage
import Foundation
import SQLite3

/// Runs an SQL file in the database, one statement at a time and in one transaction: all of it stays, or nothing (DMP-9).
///
/// What a statement does is decided by SQLite and `StatementGuard`, and not by reading it here. The few that this reads are the ones that it does not
/// run as they are.
struct ScriptRestorer {
    private let input: DumpReader
    private let handle: SQLiteHandle
    private let totalObjects: Int?
    private let options: RestoreOptions
    private let progress: DumpProgressHandler

    private var objects: Set<String> = []
    /// What the file made, or emptied to fill it. The rows that these had are gone.
    private var fresh: Set<String> = []
    private var emptied: Set<String> = []
    /// The indexes that the file makes again from their tables.
    private var rebuilt: Set<String> = []
    private var triggers: QuietTriggers
    private var rows = 0
    private var transaction = Transaction.none
    private var reported: Int64 = 0

    /// What the file says of its own one, which is left out.
    private enum Transaction { case none, open, ended }

    /// Bytes between two signs of life.
    private static let pause: Int64 = 1 << 20

    init(_ input: DumpReader, into handle: SQLiteHandle, totalObjects: Int, options: RestoreOptions, progress: @escaping DumpProgressHandler) {
        self.input = input
        self.handle = handle
        triggers = QuietTriggers(handle)
        self.totalObjects = totalObjects > 0 ? totalObjects : nil
        self.options = options
        self.progress = progress
    }

    mutating func run() throws -> DumpReport {
        sqlite3_limit(handle.pointer, SQLITE_LIMIT_SQL_LENGTH, Int32(SQLiteScriptDumper.statementLimit) + 1024)
        sqlite3_limit(handle.pointer, SQLITE_LIMIT_LENGTH, Int32(SQLiteScriptDumper.statementLimit))
        // One INSERT can have millions of rows.
        sqlite3_limit(handle.pointer, SQLITE_LIMIT_VDBE_OP, 250_000_000)
        // As every dump asks. It cannot change inside of a transaction, and dropping a table would take away the rows that point to it.
        SQLiteHandle.set(SQLITE_DBCONFIG_ENABLE_FKEY, false, handle.pointer)
        defer {
            SQLiteHandle.set(SQLITE_DBCONFIG_ENABLE_FKEY, true, handle.pointer)
            triggers.allow()
        }
        do {
            try handle.run("BEGIN IMMEDIATE")
            try runScript()
            let warnings = try brokenReferences() + triggers.warnings(filled: objects.union(rebuilt), emptied: emptied)
            try handle.run("COMMIT")
            report(nil, at: input.size)
            return DumpReport(objects: objects.count, items: rows, bytes: input.size, warnings: warnings)
        } catch {
            handle.guardian.mode = .app
            handle.rollBack()
            throw (error as? DBError)?.adding("Nothing was changed.") ?? error
        }
    }

    private func report(_ current: String?, at offset: Int64) {
        progress(DumpProgress(current: current, completedObjects: objects.count, totalObjects: totalObjects, bytes: offset, totalBytes: input.size))
    }

    private mutating func runScript() throws {
        var script = try SQLScriptReader(input, dialect: .sqlite, statementLimit: SQLiteScriptDumper.statementLimit)
        while let item = try script.next() {
            if handle.interruption.reason != nil { throw DBError.cancelled }
            if let refusal = item.refusal { throw DBError.unsupported(refusal) }
            guard case .statement(let statement) = item else { throw DBError.unsupported("The file has something that is not a statement of SQLite.") }
            do { try run(statement) } catch let error as DBError { throw error.starting(with: "Line \(statement.line)") }
            if script.offset - reported > Self.pause {
                reported = script.offset
                report(statement.summary.printable, at: script.offset)
            }
        }
        if transaction == .open { throw DBError.file("The file is cut: it starts a transaction and does not end it.") }
    }

    // MARK: Statements

    private mutating func run(_ statement: SQLScriptStatement) throws {
        let text = try statement.text(), action = ScriptStatement(text)
        if case .insertion = action {} else { triggers.allow() }
        switch action {
        case .begin: transaction = .open
        case .commit: transaction = .ended
        case .leftOut: return
        case .refused(let reason): throw DBError.unsupported(reason)
        case .sequence(let table):
            // Instead of emptying the whole list first, which would start over the counters of the tables that are not in the file.
            if let table { try handle.run("DELETE FROM main.sqlite_sequence WHERE name = \(table.asLiteral)") }
            try execute(text)
        case .creation(let kind, let name):
            if options.replacesExisting { try drop(kind, name) }
            try execute(text)
            if kind == .table || kind == .view {
                objects.insert(name.folded)
                fresh.insert(name.folded)
            }
            if kind == .trigger { triggers.expectThoseOfTheFile() }
        case .insertion(let table):
            // There is no definition to put in the place of the one of the table, so only its rows are replaced (DMP-8).
            if options.replacesExisting, fresh.insert(table.folded).inserted { try empty(table) }
            try triggers.silence(for: table)
            try execute(text)
            rows += Int(sqlite3_changes64(handle.pointer))
            objects.insert(table.folded)
        case .order(let table):
            try execute(text)
            rebuilt.insert(table.folded)
        case .other: try execute(text)
        }
    }

    private func execute(_ text: String) throws {
        let sql = try SQLText(text)
        handle.guardian.mode = .restore
        defer { handle.guardian.mode = .app }
        var end = 0
        guard let statement = try handle.prepare(sql, from: 0, end: &end) else { return }
        var rest = 0
        // The reader and SQLite must agree on where it ends.
        if let _ = try handle.prepare(sql, from: end, end: &rest) { throw DBError.unsupported("It is not clear where the statement ends.") }
        while try handle.step(statement) {}
    }

    /// Whatever has the name goes away: a view can be in the place of a table.
    private func drop(_ kind: ScriptStatement.Kind, _ name: String) throws {
        let types = kind == .table || kind == .view ? ["table", "view"] : [kind.rawValue]
        for type in types {
            let query = "SELECT name FROM main.sqlite_schema WHERE type = '\(type)' AND lower(name) = lower(\(name.asLiteral)) AND sql NOT NULL"
            guard let existing = try handle.text(query) else { continue }
            try handle.run("DROP \(type) main.\(existing.asIdentifier)")
        }
    }

    private mutating func empty(_ name: String) throws {
        guard try handle.text("SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND lower(name) = lower(\(name.asLiteral))") != nil else { return }
        triggers.silenceAll()
        emptied.insert(name.folded)
        try handle.run("DELETE FROM main.\(name.asIdentifier)")
    }

    // MARK: After the last one

    /// A dump turns the foreign keys off, and nobody else would say that something is missing.
    private func brokenReferences() throws -> [String] {
        var tables: [String] = [], count = 0
        do {
            try handle.run("PRAGMA main.foreign_key_check") { row in
                count += 1
                if case .text(let table) = row.value(0), tables.count < 10, !tables.contains(table) { tables.append(table) }
            }
        } catch DBError.server {
            // A key to a table that does not exist, or that has no such columns. SQLite lets a schema have it.
            return ["The foreign keys could not be checked, because some of them point to a table or a column that does not exist."]
        }
        guard count > 0 else { return [] }
        return ["\(counted(count, "row")) of \(quotedList(tables)) \(count == 1 ? "points" : "point") to rows that do not exist. The file or the database already had them so."]
    }
}

private extension DBError {
    func starting(with place: String) -> DBError {
        switch self {
        case .server(var error):
            error.message = "\(place): \(error.message)"
            error.position = nil
            return .server(error)
        case .unsupported(let message): return .unsupported("\(place): \(message)")
        case .file(let message) where !message.hasPrefix("Line "): return .file("\(place): \(message)")
        default: return self
        }
    }
}
