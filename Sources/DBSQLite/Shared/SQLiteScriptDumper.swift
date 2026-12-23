import DBCore
import Foundation
import Synchronization

/// Writes a database as SQL, in the form and the order of `sqlite3 .dump`: tables with their rows, the counters of `AUTOINCREMENT`, and then what
/// acts on the tables, so that a restore finds each thing that it needs and no trigger acts on the rows.
///
/// It is different in two things. A virtual table is made by its own statement and gets its rows, instead of writing in the schema and in the
/// tables of its module. So it has nothing of the rows that were deleted, and it can be restored without `writable_schema`. And a row keeps its
/// number (`rowid`), as with `--preserve-rowids`: a full-text index, for example, often finds the rows of a table by it.
public struct SQLiteScriptDumper {
    private let request: DumpRequest
    private let source: any SQLiteDumpSource
    private let catalog: SQLiteCatalog
    private let form: SQLiteCatalog.PragmaForm
    private let output: DumpWriter
    private let progress: DumpProgressHandler
    private var completed = 0
    private var total = 0
    private var rows = 0
    /// The tables with rows that get another number in a restore.
    private var renumbered: [String] = []

    /// A longer row makes a statement that this app could not restore.
    private static let longestRow = SQLiteScriptDumper.statementLimit - 1 << 16
    static let statementLimit = 256 << 20

    /// - Parameters:
    ///   - form: See `SQLiteCatalog`.
    ///   - isHidden: The tables of the service, which are left out without a word.
    public init(_ request: DumpRequest, from source: any SQLiteDumpSource, form: SQLiteCatalog.PragmaForm = .functions,
                isHidden: @escaping @Sendable (String) -> Bool = { _ in false }, to output: DumpWriter, progress: @escaping DumpProgressHandler) {
        self.request = request
        self.source = source
        self.form = form
        self.output = output
        self.progress = progress
        catalog = SQLiteCatalog(source, pragmas: form, isHidden: isHidden)
    }

    /// Everything that it reads is of one instant if the source says so. That is for the report of whoever calls.
    public mutating func run() async throws -> DumpReport {
        progress(DumpProgress(current: "Reading the definitions"))
        let schema = try await DumpedSchema(request, database: source, catalog: catalog, form: form)
        total = schema.count
        try output.write("PRAGMA foreign_keys=OFF;\nBEGIN TRANSACTION;\n")
        for table in schema.tables { try await write(table) }
        if request.content != .structureOnly, schema.hasSequences { try await writeSequences(of: schema) }
        try write(schema.views)
        // After every table has its rows, and after the views: the text of an index can come from one.
        for case (let table, .rebuilt(let statement, _)) in schema.tables.map({ ($0, $0.content) }) where request.content != .structureOnly {
            report(table.name)
            try output.write("\(statement);\n")
        }
        try write(schema.triggers + schema.indexes)
        try output.write("COMMIT;\n")
        report(nil)
        var warnings = schema.warnings
        if !renumbered.isEmpty {
            warnings.append("The rows of \(quotedList(renumbered)) get other numbers (rowid) in a restore, because a copy of only the data does not have them. If something finds "
                + "these rows by their number, copy the structure too.")
        }
        // As in a copy in a database file, and in what a restore says of this one: the indexes and the triggers are parts of the tables.
        return DumpReport(objects: schema.tables.count + schema.views.count, items: rows, bytes: output.bytes, warnings: warnings)
    }

    private mutating func write(_ definitions: [DumpedSchema.Definition]) throws {
        for definition in definitions {
            report(definition.name)
            try write(definition.sql ?? "")
            completed += 1
        }
    }

    private func write(_ definition: String) throws { try output.write(DefinitionText.terminated(definition) + "\n") }

    private func report(_ current: String?) {
        progress(DumpProgress(current: current, completedObjects: completed, totalObjects: total, bytes: output.bytes))
    }

    // MARK: Rows

    private mutating func write(_ table: DumpedSchema.Table) async throws {
        report(table.name)
        if request.content != .dataOnly { try write(table.sql) }
        defer { completed += 1 }
        guard request.content != .structureOnly else { return }
        switch table.content {
        case .rebuilt, .none: return
        case .rows, .numberedRows: break
        }
        let names = table.columns.map(\.asIdentifier)
        var query = SQLiteRowQuery(table: table.name.asIdentifier, columns: names, key: table.key.map(\.asIdentifier))
        query.givesNumbers = table.hasNumbers
        let head = "INSERT INTO \(query.table)" + (table.namesColumns ? "(\(names.joined(separator: ",")))" : "") + " VALUES("
        // Only in a table that the file makes: in another one, the number can be of a row that is already there.
        let numberedHead = table.hasNumbers && request.content != .dataOnly ? "INSERT INTO \(query.table)(\((query.key + names).joined(separator: ","))) VALUES(" : nil
        let result = try await copy(query, head: head, numberedHead: numberedHead, of: table.name)
        rows += result.rows
        if result.hasOtherNumbers, numberedHead == nil { renumbered.append(table.name) }
    }

    /// - Parameter numberedHead: For the rows whose number is not the one that a new table gives them.
    /// - Returns: How many rows there were, and whether one of them has such a number.
    private func copy(_ query: SQLiteRowQuery, head: String, numberedHead: String?, of name: String) async throws -> (rows: Int, hasOtherNumbers: Bool) {
        let state = Mutex((rows: 0, reported: ContinuousClock.now, numbers: RowNumbers()))
        let (output, progress, completed, total) = (output, progress, completed, total)
        try await source.rows(of: query) { literals, number in
            var head = head, literals = literals
            if let number, try state.withLock({ try $0.numbers.isOther(number) }), let numberedHead { (head, literals) = (numberedHead, [number] + literals) }
            let size = literals.reduce(literals.count + head.utf8.count) { $0 + $1.utf8.count }
            try Self.check(size: size, of: query)
            try output.write(head + literals.joined(separator: ",") + ");\n")
            let isDue = state.withLock { state in
                state.rows += 1
                guard state.rows.isMultiple(of: 256), .now - state.reported > .milliseconds(100) else { return false }
                state.reported = .now
                return true
            }
            if isDue { progress(DumpProgress(current: name, completedObjects: completed, totalObjects: total, bytes: output.bytes)) }
        }
        return state.withLock { ($0.rows, $0.numbers.hasOthers) }
    }

    /// The numbers that SQLite gives by itself to the rows of a new table: from 1, and then one more than the largest.
    private struct RowNumbers {
        private var last: Int64?
        private(set) var hasOthers = false

        /// The rows come in the order of their numbers.
        mutating func isOther(_ literal: String) throws -> Bool {
            guard let number = Int64(literal) else { throw DBError.protocolViolation("The database gave a row without its number.") }
            // Its documentation does not say what comes after a negative one.
            let next: Int64? = if let last { last > 0 && last < .max ? last + 1 : nil } else { 1 }
            last = number
            if number != next { hasOthers = true }
            return number != next
        }
    }

    static func check(size: Int, of query: SQLiteRowQuery) throws {
        guard size > longestRow else { return }
        throw DBError.unsupported("A row of \(query.table.printable) takes \(byteCount(Int64(size))), and this app does not restore SQL with more than "
            + "\(byteCount(Int64(longestRow))) at once.")
    }

    /// The last number that each `AUTOINCREMENT` gave. The lines are the ones of `sqlite3`, which every restore knows. In a copy of some tables, the
    /// counters of the other tables of the target must stay.
    private func writeSequences(of schema: DumpedSchema) async throws {
        let names = Set(schema.tables.map(\.name.folded))
        let counters = try await source.named(["SELECT name, \(SQLiteLiteral.expression(of: "seq")) AS seq FROM sqlite_sequence ORDER BY rowid"])[0].compactMap { row in
            row.text("name").flatMap { name in names.contains(name.folded) ? row.text("seq").map { (name: name, value: $0) } : nil }
        }
        guard !counters.isEmpty else { return }
        try output.write("PRAGMA writable_schema=ON;\nCREATE TABLE IF NOT EXISTS sqlite_sequence(name,seq);\n")
        if schema.isWhole { try output.write("DELETE FROM sqlite_sequence;\n") }
        for (name, value) in counters {
            if !schema.isWhole { try output.write("DELETE FROM sqlite_sequence WHERE name=\(name.asLiteral);\n") }
            try output.write("INSERT INTO sqlite_sequence VALUES(\(name.asLiteral),\(value));\n")
        }
        try output.write("PRAGMA writable_schema=OFF;\n")
    }
}
