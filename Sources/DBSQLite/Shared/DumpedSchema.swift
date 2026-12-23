import DBCore
import Foundation

/// What of a database goes in an SQL file, and what the report must say that does not.
struct DumpedSchema {
    struct Table {
        let name: String
        let sql: String
        let relation: SQLiteCatalog.Relation
        let content: Content
        /// A hidden column of a full-text index, with the number of the language of each row. Without it, the restored rows cannot be found by it.
        var languageColumn: String?
        /// Without the generated ones.
        var columns: [String] = []
        /// The names of `columns` have to be in each `INSERT`.
        var namesColumns = false
        var key: [String] = []
        /// `key` is the number that SQLite gives to each row, and no column has it.
        var hasNumbers = false
    }

    /// Where the rows of a table are.
    enum Content {
        case rows
        /// `INSERT` also needs their number, which other tables can use to find them.
        case numberedRows
        /// It is an index of another table or of a view, and this statement makes it again.
        case rebuilt(String, from: String)
        /// It has none of its own.
        case none
    }

    private(set) var tables: [Table] = []
    private(set) var views: [Definition] = []
    private(set) var triggers: [Definition] = []
    private(set) var indexes: [Definition] = []
    /// The tables that have a number in `sqlite_sequence`.
    private(set) var hasSequences = false
    private(set) var isWhole: Bool
    private(set) var warnings: [String] = []

    typealias Definition = SQLiteCatalog.Definition

    var count: Int { tables.count + views.count + triggers.count + indexes.count }

    init(_ request: DumpRequest, database: any SQLiteReading, catalog: SQLiteCatalog, form: SQLiteCatalog.PragmaForm) async throws {
        let relations = try await catalog.relations()
        let entries = try await database.named(["SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid"])[0]
        let known = Dictionary(relations.map { ($0.name.folded, $0) }) { first, _ in first }
        hasSequences = known["sqlite_sequence"] != nil
        isWhole = request.objects == nil
        let listed = Set(relations.filter(catalog.isListed).map(\.name.folded))
        let chosen = try request.objects.map { try Self.choose($0, of: listed) } ?? listed

        for entry in entries {
            guard let definition = Definition(entry), let sql = definition.sql else { continue }
            try Self.check(definition, sql)
            let name = definition.name.folded, owner = entry.text("tbl_name")?.folded ?? ""
            switch definition.type {
            case "table":
                guard chosen.contains(name), let relation = known[name] else { continue }
                try add(definition, sql, relation, exists: { known[$0.folded] != nil })
            case "view": if chosen.contains(name) { views.append(definition) }
            case "trigger": if chosen.contains(owner) { triggers.append(definition) }
            case "index": if chosen.contains(owner) { indexes.append(definition) }
            default: throw DBError.file("The schema of the database is damaged: “\(definition.name.printable)” is of the type “\(definition.type.printable)”.")
            }
        }
        if !isWhole, request.content != .dataOnly {
            warnings.append("Only the chosen tables, with their indexes and triggers, and the chosen views are in the copy. Other tables that they use are not.")
        }
        if request.content == .dataOnly {
            if !isWhole, !views.isEmpty { warnings.append("Not in the copy, because a view has no data of its own: \(quotedList(views.map(\.name))).") }
            (views, triggers, indexes) = ([], [], [])
        }
        // It gives no error, but what is found is what the target has.
        for case (let table, .rebuilt(_, let owner)) in tables.map({ ($0, $0.content) }) where request.content != .structureOnly && !chosen.contains(owner.folded) {
            warnings.append("“\(table.name.printable)” is a full-text index of “\(owner.printable)”, which is not in the copy. A restore needs it in the database.")
        }
        if isWhole, request.content != .dataOnly, known["sqlite_stat1"] != nil {
            warnings.append("The statistics that make queries faster (ANALYZE) are not in an SQL file. After a restore, run ANALYZE.")
        }
        if count == 0 { warnings.append("The copy is empty: there is nothing to copy in the database.") }
        if request.content != .structureOnly { try await readColumns(database, form, indexed: Set(entries.compactMap(Self.tableWithOwnIndex))) }
    }

    static func choose(_ objects: [ObjectRef], of listed: Set<String>) throws -> Set<String> {
        guard !objects.isEmpty else { throw DBError.unsupported("There is nothing to copy: no table was chosen.") }
        let missing = objects.filter { ($0.schema.map { $0.folded != "main" } ?? false) || !listed.contains($0.name.folded) }
        guard missing.isEmpty else {
            throw DBError.server(ServerError(message: "The database does not have \(quotedList(missing.map(\.qualifiedName))).", code: "SQLITE_ERROR"))
        }
        return Set(objects.map(\.name.folded))
    }

    /// SQLite only runs the first statement of a definition. In an SQL file, the rest would run too.
    private static func check(_ definition: Definition, _ sql: String) throws {
        guard !DefinitionText.isOneStatement(sql) else { return }
        throw DBError.file("The definition of “\(definition.name.printable)” has more than one statement, which SQLite never writes. The database is damaged, or "
            + "somebody made it to run something when it is restored. It cannot be copied to an SQL file.")
    }

    // MARK: Virtual tables

    /// - Parameter exists: Whether the database has a table or a view with this name.
    private mutating func add(_ definition: Definition, _ sql: String, _ relation: SQLiteCatalog.Relation, exists: (String) -> Bool) throws {
        func table(_ content: Content) -> Table { Table(name: definition.name, sql: sql, relation: relation, content: content) }
        guard relation.kind == .virtual else { return tables.append(table(.rows)) }
        let name = definition.name.asIdentifier
        let module = DefinitionText.module(sql)
        switch module {
        case "fts3", "fts4", "fts5":
            // The rows and not the index, which can keep the words of the ones that were deleted.
            guard let options = DefinitionText.moduleArguments(sql).map(FullTextOptions.init) else { return leaveOut(definition) }
            switch options.content {
            case nil:
                var indexed = table(.numberedRows)
                // The other versions take these for columns, or do not take them.
                indexed.languageColumn = module == "fts4" ? options.language : nil
                tables.append(indexed)
                if module == "fts5", options.hasLocales {
                    warnings.append("“\(definition.name.printable)” can keep the language of each text (locale=1), which an SQL file does not have. A database file does.")
                }
            case "":
                warnings.append("“\(definition.name.printable)” is a full-text index that does not keep its text, so the copy has it empty.")
                tables.append(table(.none))
            case let owner? where !exists(owner):
                // It would stop the restore.
                warnings.append("“\(definition.name.printable)” is a full-text index of “\(owner.printable)”, which the database does not have, so the copy has it empty.")
                tables.append(table(.none))
            case let owner?: tables.append(table(.rebuilt("INSERT INTO \(name)(\(name)) VALUES('rebuild')", from: owner)))
            }
        case "rtree", "rtree_i32", "geopoly": tables.append(table(.rows))
        case "fts5vocab", "fts4aux": tables.append(table(.none))
        default: leaveOut(definition)
        }
    }

    private mutating func leaveOut(_ definition: Definition) {
        warnings.append("Not in the copy, because it is a virtual table of a kind that this app does not know: “\(definition.name.printable)”.")
    }

    private struct FullTextOptions {
        /// The table that has the text. `nil` when it is the virtual table itself, and empty when none has it.
        var content: String?
        /// `languageid="lid"`, of FTS4.
        var language: String?
        /// `locale=1`, of FTS5. Only its own functions show them.
        var hasLocales = false

        init(_ arguments: [String]) {
            for argument in arguments {
                guard let equals = argument.firstIndex(of: "=") else { continue }
                let value = String(argument[argument.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"`[]")))
                switch argument[..<equals].trimmingCharacters(in: .whitespacesAndNewlines).folded {
                case "content": content = value
                case "languageid": language = value.isEmpty ? nil : value
                case "locale": hasLocales = value != "0"
                default: break
                }
            }
        }
    }

    // MARK: Columns

    /// SQLite makes an index without SQL for each `UNIQUE` and for each key that is not the number of the row.
    private static func tableWithOwnIndex(_ entry: NamedRows.Row) -> String? { entry.text("type") == "index" && entry.text("sql") == nil ? entry.text("tbl_name")?.folded : nil }

    /// - Parameter indexed: The tables with an index that SQLite made by itself.
    private mutating func readColumns(_ database: any SQLiteReading, _ form: SQLiteCatalog.PragmaForm, indexed: Set<String>) async throws {
        var hidden: [String] = []
        let rows = try await database.named(tables.map { form.call("table_xinfo", $0.name) })
        for (position, rows) in rows.enumerated() {
            let columns = rows.compactMap { row in row.text("name").map { (name: $0, hidden: row.integer("hidden") ?? 0, key: row.integer("pk") ?? 0, type: row.text("type") ?? "") } }
            let written = columns.filter { $0.hidden == 0 }.map(\.name)
            guard !written.isEmpty else { throw DBError.file("The columns of “\(tables[position].name.printable)” cannot be read.") }
            let rowID = SQLiteCatalog.rowNumberName(besides: columns.map(\.name))
            tables[position].columns = written
            if case .numberedRows = tables[position].content {
                // In a virtual table the name of a column can be `rowid` too, and then nothing gives the number.
                guard let rowID else { throw DBError.unsupported("The rows of “\(tables[position].name.printable)” cannot be copied, because its columns hide their numbers.") }
                tables[position].columns.insert(rowID, at: 0)
                if let name = tables[position].languageColumn {
                    if let column = columns.first(where: { $0.name.folded == name.folded && $0.hidden == 1 })?.name {
                        tables[position].columns.append(column)
                    } else {
                        warnings.append("The language of the rows of “\(tables[position].name.printable)” is not in the copy, because its column cannot be read.")
                    }
                }
            }
            tables[position].namesColumns = tables[position].columns.count != columns.count(where: { $0.hidden == 0 }) || columns.contains { $0.hidden > 1 }
            let table = tables[position], keys = columns.filter { $0.key > 0 }
            // `INTEGER PRIMARY KEY DESC` is not the number of the row, and it has an index. To take another table for one like it does no harm.
            let isNumberInColumn = keys.count == 1 && keys[0].type.folded == "integer" && !(indexed.contains(table.name.folded) && table.sql.folded.contains("desc"))
            if case .rows = table.content, table.relation.kind == .table, !table.relation.isWithoutRowID, !isNumberInColumn {
                if rowID == nil { hidden.append(table.name) } else { tables[position].hasNumbers = true }
            }
            tables[position].key = tables[position].relation.isWithoutRowID ? columns.filter { $0.key > 0 }.sorted { $0.key < $1.key }.map(\.name) : rowID.map { [$0] } ?? []
        }
        guard !hidden.isEmpty else { return }
        warnings.append("The numbers of the rows (rowid) of \(quotedList(hidden)) are not in the copy, because the columns hide them. If something finds these rows by their number, "
            + "it can find other ones after a restore. A database file keeps them.")
    }
}
