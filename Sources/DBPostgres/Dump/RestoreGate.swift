import DBCore
import DBLanguage
import Foundation

/// Decides what `pg_restore` can run in the server. What it sends comes from the archive, and an archive can put a statement in places that
/// nobody reads before a restore, such as the rows of a table. So only this passes:
/// - The statements that the inspection read (DMP-7).
/// - The rows of the tables that the archive creates, and of the ones that somebody saw that it fills.
/// - The content of the large objects that it creates.
/// - What the tool does by itself, whatever the archive has.
///
/// The restore is one transaction, so stopping at anything else undoes everything.
struct RestoreGate: Sendable {
    /// What a message does.
    enum Effect: Equatable {
        case nothing, work, commit
        /// The message has to go in these words.
        case rewritten(Data)
    }

    /// How the server reads the next statement, by what it says about itself.
    struct Reading: Sendable {
        var hasStandardStrings = true
        var encoding: String?
    }

    private let statements: ArchiveStatements
    /// The ones that can get rows.
    private let tables: Set<TableName>
    /// To read a statement in the same way as the whole script.
    private let scratch: TemporaryFile
    private var hasStarted = false, hasEnded = false
    /// Where the tool goes before the entries of an archive of before 2018.
    private var schema: [UInt8]?
    /// The archive created something that can run for the rows, and send them to another table. `pg_dump` does it after all of them.
    private var code: String?
    /// Large objects.
    private var created: Set<UInt32> = []

    init(statements: ArchiveStatements, tables: Set<TableName>, folder: String) throws(DBError) {
        self.statements = statements
        self.tables = tables
        scratch = try TemporaryFile(in: folder)
    }

    /// - Parameter query: What goes to the server, with one or more statements.
    mutating func check(_ query: Data, _ reading: Reading) throws(DBError) -> Effect {
        if let encoding = reading.encoding, !PostgresEncoding.keepsQuotes(encoding) { throw .unsupported(PostgresEncoding.refusal(encoding, in: "The archive")) }
        // Exactly in this way they are of the tool. The same word in the archive comes with something else.
        if query == Data("BEGIN".utf8), !hasStarted {
            hasStarted = true
            return .work
        }
        if query == Data("COMMIT".utf8), hasStarted, !hasEnded {
            hasEnded = true
            return .commit
        }
        if let rows = RowStatement(query, hasStandardStrings: reading.hasStandardStrings) {
            let name = String(decoding: rows.name, as: UTF8.self).forDisplay(limit: 160)
            guard let schema = rows.schema ?? schema else { throw Self.refusal("puts rows in \(name) and does not say its schema") }
            let table = TableName(schema: schema, name: rows.name)
            guard tables.contains(table) else { throw Self.refusal("puts rows in \(table.text), which is not in its list of tables") }
            if let code { throw Self.refusal("has \(code) before the rows of \(table.text), so it could change them or send them to another table") }
            try checkPlace()
            // The schema of a name alone is a setting, and anything that the archive runs can change it.
            return rows.schema == nil ? .rewritten(rows.text(query, for: table)) : .work
        }
        if Self.isOfTool(query) { return .work }
        let found = try read(query, reading.hasStandardStrings)
        guard !found.isEmpty else { return .nothing }
        for statement in found {
            try check(statement, reading.hasStandardStrings)
            schema = SearchPath.schema(chosenBy: statement.bytes) ?? schema
            if statement.verb == "CREATE", ArchiveRows.codeKinds.contains(statement.objectKind) { code = code ?? statement.summary.forDisplay(limit: 200) }
        }
        try checkPlace()
        return .work
    }

    /// What of the rows can be known before anything runs.
    static func check(_ rows: ArchiveRows, _ statements: ArchiveStatements, in folder: String) throws(DBError) {
        if let odd = rows.oddStatement {
            var gate = try RestoreGate(statements: statements, tables: [], folder: folder)
            _ = try gate.check(Data("BEGIN".utf8), Reading())
            // It says why, in most cases.
            _ = try gate.check(odd, Reading())
            throw refusal("has rows in a way that is not of pg_dump")
        }
        // The rows of a view are of other tables, which the archive does not say.
        if let view = rows.entries.first(where: { statements.views.contains($0.target) }) { throw refusal("puts rows in the view \(view.target.text)") }
    }

    // MARK: Large objects

    /// The numbers of the functions that write them. They are the same in every server.
    private static let open: Int32 = 952, create: Int32 = 715
    /// What `checkCall` needs of a message.
    static let callHead = 32

    /// The tool writes the large objects with calls to functions, and not with statements.
    /// - Parameter call: The start of the message: the function, the formats of its arguments, and the arguments with their length.
    mutating func checkCall(_ call: Data) throws(DBError) {
        var reader = ByteReader(ArraySlice(call))
        let function = try reader.int32()
        guard function == Self.open || function == Self.create else { return }
        for _ in 0..<(try reader.count()) { _ = try reader.int16() }
        guard try reader.count() > 0, try reader.int32() == 4 else { throw ByteReader.malformed }
        let number = try reader.oid()
        // Archives of before 2010 have no statement for it. The server does not let anybody create one that exists.
        if function == Self.create { created.insert(number) }
        guard created.contains(number) || statements.creates("LARGE OBJECT \(number)") else {
            throw Self.refusal("writes in the large object \(number), and does not create it")
        }
    }

    // MARK: Statements

    private static let transactionVerbs: Set<Substring> = [
        "BEGIN", "START", "COMMIT", "END", "ABORT", "ROLLBACK", "SAVEPOINT", "RELEASE", "PREPARE",
    ]

    private func check(_ statement: SQLScriptStatement, _ hasStandardStrings: Bool) throws(DBError) {
        if let refusal = statement.refusal { throw .unsupported("The archive has something else among the rows of its tables. \(PostgresArchive.withoutLine(refusal))") }
        let summary = statement.summary.forDisplay(limit: 200)
        guard !Self.transactionVerbs.contains(statement.verb) else { throw Self.refusal("has a statement about transactions, \(summary), and the restore is only one") }
        guard !statements.contains(statement, hasStandardStrings: hasStandardStrings), !statement.isSettingOfTool else { return }
        // Read in another way, it could be another statement.
        guard !statements.contains(statement, hasStandardStrings: !hasStandardStrings) else {
            throw Self.refusal("changes standard_conforming_strings in a way that \(AppIdentity.appName) cannot follow")
        }
        throw .unsupported(ArchiveStatements.refusal(ofRows: statement))
    }

    private func checkPlace() throws(DBError) {
        guard hasStarted else { throw Self.refusal("has something to run before the transaction of the restore starts") }
        guard !hasEnded else { throw Self.refusal("ends the transaction of the restore before its time") }
    }

    /// The questions that the tool and its library ask: at the start, and before the first large object.
    private static func isOfTool(_ query: Data) -> Bool {
        guard query.count < 1000 else { return false }
        let text = String(decoding: query, as: UTF8.self).trimmingCharacters(in: [" ", "\n", ";"])
        if ["SELECT pg_catalog.set_config('search_path', '', false)", "SELECT pg_catalog.pg_is_in_recovery()"].contains(text) { return true }
        guard text.hasPrefix("select proname, oid from pg_catalog.pg_proc where proname in (") else { return false }
        let plan = StatementPlan(text, isLexerExact: true)
        return plan.isExact && plan.pieces.count == 1 && plan.pieces[0].isPlainRead
    }

    private func read(_ query: Data, _ hasStandardStrings: Bool) throws(DBError) -> [SQLScriptStatement] {
        let setting = hasStandardStrings ? "" : "SET standard_conforming_strings = off;\n"
        // The end is for a last statement without it, and for a comment.
        try scratch.replaceContents(with: Data(setting.utf8), query, Data("\n;\n".utf8))
        var found: [SQLScriptStatement] = []
        do {
            var reader = try SQLScriptReader(DumpReader(scratch.file), dialect: .postgres, chunkSize: 1 << 16)
            while let item = try reader.next() {
                switch item {
                case .statement(let statement) where statement.offset < setting.utf8.count: continue
                case .statement(let statement): found.append(statement)
                case .copy(let statement):
                    // What follows would be read as rows. It is not one of `pg_dump`, which was seen before.
                    throw Self.refusal("has rows in a way that is not of pg_dump: \(statement.summary.forDisplay(limit: 200))")
                case .clientCommand(let command): throw Self.refusal("has a command for psql, \(command.name.forDisplay(limit: 40))")
                case .copyData, .copyEnd: break
                }
            }
        } catch DBError.unsupported(let reason) {
            throw .unsupported(reason)
        } catch {
            throw Self.refusal("has a statement that \(AppIdentity.appName) cannot read")
        }
        return found
    }

    private static func refusal(_ problem: String) -> DBError { .unsupported("The archive \(problem). That is not allowed in a restore.") }
}
