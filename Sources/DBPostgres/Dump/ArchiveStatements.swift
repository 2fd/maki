import DBCore
import DBLanguage
import Foundation

/// The statements of an archive other than its rows, as `pg_restore` itself writes them. In a restore nothing else can run, because it is
/// what somebody read before (DMP-7).
struct ArchiveStatements: Sendable {
    /// More than any real archive. Only a key of each one stays in memory.
    private static let maximum = 20_000_000

    private var keys: Set<Int> = []
    /// See `SQLScriptStatement.createdObjects`.
    private var created: Set<Int> = []
    /// The ones that were not there before, if the restore gets to its end.
    private(set) var newTables: Set<TableName> = []
    /// The new ones whose rows are in another server.
    private(set) var foreignTables: Set<TableName> = []
    private(set) var views: Set<TableName> = []
    /// The ones that it does not create, and that have as their own the rows of others: these are partitions of them, or inherit from them.
    private(set) var extendedTables: [TableName] = []

    /// - Throws: When the archive could never be restored.
    init(_ script: DumpReader) throws {
        // Of the names without one.
        var schema: [UInt8]?
        var extended: Set<TableName> = []
        try Self.read(script) { statement, hasStandardStrings in
            guard keys.count < Self.maximum else { throw DBError.unsupported("The archive has too many statements.") }
            if let refusal = statement.refusal { throw DBError.unsupported("\(PostgresArchive.withoutLine(refusal))\nThe archive cannot be restored.") }
            keys.insert(Self.key(of: statement, hasStandardStrings))
            guard !statement.movesNames else {
                throw DBError.unsupported("""
                    The archive changes the name or the schema of something with \(statement.summary.forDisplay(limit: 200)), so its rows could go to another table. \
                    pg_dump never does that, and the archive cannot be restored.
                    """)
            }
            schema = statement.searchPath(after: schema)
            for object in statement.createdObjects(in: schema) { created.insert(object.hashValue) }
            if statement.verb == "CREATE", statement.relation != nil { try note(statement, in: schema) }
            guard let joins = statement.tableJoins else { throw Self.unknown(statement) }
            func table(_ name: [String]) -> TableName { TableName(schema: name.count == 2 ? Array(name[0].utf8) : schema ?? [], name: Array(name[name.count - 1].utf8)) }
            for join in joins {
                let child = table(join.child), parent = table(join.parent)
                // It would go away with the other one, and nothing would say its name then.
                guard statement.verb == "CREATE" || isNew(child) else {
                    throw DBError.unsupported("""
                        The archive makes \(child.text) a part of \(parent.text), and does not create it. pg_dump never does that, and the archive cannot be restored.
                        """)
                }
                if extended.insert(parent).inserted { extendedTables.append(parent) }
            }
        }
        extendedTables.removeAll(where: isNew)
    }

    private func isNew(_ table: TableName) -> Bool { newTables.contains(table) || foreignTables.contains(table) }

    private mutating func note(_ statement: SQLScriptStatement, in schema: [UInt8]?) throws {
        guard let relation = CreatedRelation(statement.bytes) else { throw Self.unknown(statement) }
        guard let schema = relation.schema ?? schema else {
            // Nobody knows where it is. The rows of a table are then for one that the archive does not create, and the ones of a view for any other.
            guard !relation.isView else { throw Self.unknown(statement) }
            return
        }
        let table = TableName(schema: schema, name: relation.name)
        if relation.isView { views.insert(table) }
        guard relation.isNewTable else { return }
        if relation.isForeign { foreignTables.insert(table) } else { newTables.insert(table) }
    }

    private static func unknown(_ statement: SQLScriptStatement) -> DBError {
        .unsupported("The archive has a \(statement.summary.forDisplay(limit: 200)) that is not of pg_dump, so it cannot be restored.")
    }

    /// - Parameter hasStandardStrings: How the server reads it. In another way it would be another statement.
    func contains(_ statement: SQLScriptStatement, hasStandardStrings: Bool) -> Bool { keys.contains(Self.key(of: statement, hasStandardStrings)) }

    /// - Parameter object: See `SQLScriptStatement.deletedObject`.
    func creates(_ object: String) -> Bool { created.contains(object.hashValue) }

    /// - Parameter script: What the entries with rows have besides them. `pg_dump` writes only comments there.
    func checkRows(in script: DumpReader) throws {
        try Self.read(script) { statement, hasStandardStrings in
            guard contains(statement, hasStandardStrings: hasStandardStrings) || statement.isSettingOfTool else { throw DBError.unsupported(Self.refusal(ofRows: statement)) }
        }
    }

    static func refusal(ofRows statement: SQLScriptStatement) -> String {
        "The archive has \(statement.summary.forDisplay(limit: 200)) among the rows of its tables. That is not allowed in a restore."
    }

    /// What a restore that replaces what exists would run before anything else, if it is not to delete something that the archive has.
    /// - Parameter script: The same one, made to replace.
    func oddDeletions(in script: DumpReader) throws -> [String] {
        var odd: [String] = []
        try Self.read(script) { statement, hasStandardStrings in
            guard odd.count < 100, !contains(statement, hasStandardStrings: hasStandardStrings), statement.deletedObject.map(creates) != true else { return }
            let summary = statement.summary.forDisplay(limit: 200)
            if !odd.contains(summary) { odd.append(summary) }
        }
        return odd
    }

    // MARK: Reading

    private static func read(_ script: DumpReader, _ body: (SQLScriptStatement, _ hasStandardStrings: Bool) throws -> Void) throws {
        var reader = try SQLScriptReader(script, dialect: .postgres), hasStandardStrings = true
        while let item = try reader.next() {
            switch item {
            case .statement(let statement):
                try body(statement, hasStandardStrings)
                hasStandardStrings = statement.standardStrings ?? hasStandardStrings
            case .copy(let statement):
                throw DBError.unsupported("The archive has rows for \(statement.summary.forDisplay(limit: 200)) among its definitions, so it is not of pg_dump.")
            // `pg_restore` writes them only in a script. In a definition, the server would not know one, and the restore would stop there.
            case .clientCommand, .copyData, .copyEnd: break
            }
        }
    }

    private static func key(of statement: SQLScriptStatement, _ hasStandardStrings: Bool) -> Int {
        // The seed changes in each run of the app, so no file can have two statements with the same key on purpose.
        var hasher = Hasher()
        hasher.combine(hasStandardStrings)
        statement.bytes.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}

extension PostgresEncoding {
    /// Why a restore stops when the server says that the client speaks in one that does not keep the quotes.
    /// - Parameter place: The start of a sentence, like `The archive`.
    static func refusal(_ name: String, in place: String) -> String {
        """
        \(place) sends its text in \(name.forDisplay(limit: 40)), an encoding in which \(AppIdentity.appName) cannot tell where a statement ends. Make the \
        dump again with “pg_dump --encoding=UTF8”.
        """
    }
}
