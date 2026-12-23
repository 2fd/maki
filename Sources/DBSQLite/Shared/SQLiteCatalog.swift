import DBCore
import Foundation

/// What a database of SQLite has, from its schema and its PRAGMAs. The three drivers share it.
///
/// It is only as consistent as `SQLiteReading`: the schema can change between two of its reads.
public struct SQLiteCatalog: Sendable {
    /// How it asks for what the schema does not say. Both give the same.
    public enum PragmaForm: Sendable {
        /// `SELECT * FROM pragma_index_list('t', 'main')`, which every server takes for a read.
        case functions
        /// `PRAGMA index_list('t')`
        case statements

        func call(_ name: String, _ argument: String? = nil) -> String {
            let argument = argument.map(\.asLiteral)
            return switch self {
            // Only this one has no place for the schema.
            case .functions: "SELECT * FROM pragma_\(name)(\(argument ?? "")\(argument == nil || name == "table_list" ? "" : ", 'main'"))"
            case .statements: "PRAGMA \(name)" + (argument.map { "(\($0))" } ?? "")
            }
        }
    }

    private let database: any SQLiteReading
    private let pragmas: PragmaForm
    private let isHidden: @Sendable (String) -> Bool

    /// - Parameter isHidden: Whether a table is of the service, and not of the user. The ones of SQLite never show up.
    public init(_ database: any SQLiteReading, pragmas: PragmaForm = .functions, isHidden: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.database = database
        self.pragmas = pragmas
        self.isHidden = isHidden
    }

    // MARK: Lists

    /// Tables, virtual tables and views, by name. Without the tables of SQLite itself and the ones where a virtual table keeps its data.
    public func objects() async throws -> [ObjectInfo] {
        let relations = try await relations()
        let modules = try await modules(for: relations)
        let estimates = try await estimates(for: relations)
        return relations.filter(isListed).map { relation in
            ObjectInfo(ref: ObjectRef(name: relation.name, kind: relation.kind == .view ? .view : .table), estimatedRows: estimates[relation.name.folded],
                       comment: relation.kind == .virtual ? "Virtual table" + (modules[relation.name.folded].map { " (\($0))" } ?? "") : nil)
        }.sorted { $0.ref.name.localizedStandardCompare($1.ref.name) == .orderedAscending }
    }

    struct Relation: Sendable {
        enum Kind: String, Sendable { case table, view, virtual, shadow }
        let name: String
        let kind: Kind
        let isWithoutRowID: Bool
        let isStrict: Bool

        /// Reserved: nobody else can make a table with such a name.
        var isInternal: Bool { name.folded.hasPrefix("sqlite_") }

        fileprivate init?(_ row: NamedRows.Row) {
            // A temporary table is only of one session.
            guard row.text("schema")?.folded == "main", let name = row.text("name"), let type = row.text("type"), let kind = Kind(rawValue: type) else { return nil }
            self.name = name
            self.kind = kind
            isWithoutRowID = row.flag("wr")
            isStrict = row.flag("strict")
        }
    }

    func isListed(_ relation: Relation) -> Bool { relation.kind != .shadow && !relation.isInternal && !isHidden(relation.name) }

    /// Everything that has columns, also what `objects` leaves out.
    func relations() async throws -> [Relation] {
        try await database.named([pragmas.call("table_list")])[0].compactMap(Relation.init).sorted { $0.name < $1.name }
    }

    private func modules(for relations: [Relation]) async throws -> [String: String] {
        guard relations.contains(where: { $0.kind == .virtual && isListed($0) }) else { return [:] }
        let rows = try await database.named(["SELECT name, sql FROM sqlite_schema WHERE type = 'table' AND rootpage = 0"])[0]
        return Dictionary(rows.compactMap { row in
            guard let name = row.text("name"), let module = row.text("sql").flatMap(DefinitionText.module) else { return nil }
            return (name.folded, module)
        }) { first, _ in first }
    }

    /// From the last `ANALYZE`, if there was one.
    private func estimates(for relations: [Relation]) async throws -> [String: Int] {
        guard relations.contains(where: { $0.name.folded == "sqlite_stat1" }) else { return [:] }
        // A file can have a view with this name, or another shape. Then there are no estimates, which is never an error.
        let rows: [NamedRows.Row]
        do { rows = try await database.named(["SELECT tbl, max(CAST(stat AS INTEGER)) AS rows FROM sqlite_stat1 GROUP BY tbl"])[0] } catch {
            if Task.isCancelled { throw DBError.cancelled }
            // Somebody has to know (D1-2).
            if case .server(let alarm)? = error as? DBError, alarm.code == ServerError.readChangedDatabase { throw error }
            return [:]
        }
        return Dictionary(rows.compactMap { row in
            guard let name = row.text("tbl"), let count = row.integer("rows"), count >= 0 else { return nil }
            return (name.folded, count)
        }) { first, _ in first }
    }

    // MARK: One object

    /// - Throws: `DBError.server` when there is no table or view with this name.
    public func structure(of object: ObjectRef) async throws -> ObjectStructure {
        let name = Self.internalName(object.name)
        let rows = try await database.named([
            pragmas.call("table_list", name),
            pragmas.call("table_xinfo", name),
            pragmas.call("index_list", name),
            pragmas.call("foreign_key_list", name),
            // `lower` changes only ASCII, as SQLite does to compare names.
            "SELECT type, name, sql FROM sqlite_schema WHERE lower(tbl_name) = lower(\(name.asLiteral)) ORDER BY rowid",
        ])
        guard let relation = rows[0].compactMap(Relation.init).first, !rows[1].isEmpty else { throw Self.missing(name) }
        let listed = rows[2], definitions = rows[4].compactMap(Definition.init)

        let parents = Self.parentsWithoutColumns(rows[3])
        let more = try await database.named(listed.map { pragmas.call("index_xinfo", $0.text("name") ?? "") } + parents.map { pragmas.call("table_xinfo", $0) })
        let indexes = zip(listed, more).map { Self.index($0, columns: $1, definitions: definitions) }
        let parentKeys = Dictionary(zip(parents.map(\.folded), more.dropFirst(listed.count).map(Self.primaryKey))) { first, _ in first }

        let ref = ObjectRef(schema: object.schema, name: relation.name, kind: relation.kind == .view ? .view : .table)
        var structure = ObjectStructure(ref: ref, columns: Self.columns(rows[1], of: relation, hasPrimaryIndex: indexes.contains(where: \.isPrimary)), indexes: indexes,
                                        foreignKeys: Self.foreignKeys(rows[3], parentKeys: parentKeys), ddl: Self.ddl(definitions))
        if structure.identityColumns.isEmpty, let number = Self.rowNumber(of: relation, columns: structure.columns) { structure.columns.insert(number, at: 0) }
        return structure
    }

    /// Only the columns, with fewer reads for most tables.
    public func columns(of object: ObjectRef) async throws -> [ColumnInfo] {
        let name = Self.internalName(object.name)
        let rows = try await database.named([
            pragmas.call("table_list", name), pragmas.call("table_xinfo", name), pragmas.call("index_list", name),
        ])
        guard let relation = rows[0].compactMap(Relation.init).first, !rows[1].isEmpty else { throw Self.missing(object.name) }
        let columns = Self.columns(rows[1], of: relation, hasPrimaryIndex: rows[2].contains { $0.text("origin") == "pk" })
        guard relation.kind == .table, !columns.contains(where: \.isPrimaryKey) else { return columns }
        // The indexes decide whether something else tells its rows apart.
        return try await structure(of: object).columns
    }

    // MARK: Rows without a key

    /// Every table has a number for each row, unless it is `WITHOUT ROWID`. When a table has nothing else that identifies a row, the number is shown as
    /// one more column: it is what lets its rows be edited (DAT-5). `nil` if the table has no such number, or if its own columns hide it.
    private static func rowNumber(of relation: Relation, columns: [ColumnInfo]) -> ColumnInfo? {
        guard relation.kind == .table, !relation.isInternal, !relation.isWithoutRowID, let name = rowNumberName(besides: columns.map(\.name)) else { return nil }
        return ColumnInfo(name: name, typeName: "INTEGER", kind: .integer, isNullable: false, isPrimaryKey: true, isGenerated: true, comment: rowNumberNote)
    }

    static func rowNumberName(besides columns: [String]) -> String? {
        let names = Set(columns.map(\.folded))
        return SQLiteRowID.names.first { !names.contains($0) }
    }

    static let rowNumberNote = "The number that SQLite gives to the row. It is not a column of the table."

    /// `table_list` only finds the schema by the name that it had first.
    private static func internalName(_ name: String) -> String { name.folded == "sqlite_schema" ? "sqlite_master" : name }

    static func missing(_ name: String) -> DBError {
        .server(ServerError(message: "There is no table or view “\(name.printable)” in this database.", code: "SQLITE_ERROR"))
    }

    /// An entry of `sqlite_schema`.
    struct Definition {
        let type: String
        let name: String
        /// `nil` for the index of a constraint.
        let sql: String?

        init?(_ row: NamedRows.Row) {
            guard let type = row.text("type"), let name = row.text("name") else { return nil }
            self.type = type
            self.name = name
            sql = row.text("sql")
        }
    }

    // MARK: Reading the PRAGMAs

    private static func columns(_ rows: [NamedRows.Row], of relation: Relation, hasPrimaryIndex: Bool) -> [ColumnInfo] {
        let keyLength = rows.count { ($0.integer("pk") ?? 0) > 0 }
        return rows.compactMap { row in
            // 1 is for the hidden columns of a virtual table, which `SELECT *` does not give.
            let hidden = row.integer("hidden") ?? 0
            guard let name = row.text("name"), hidden != 1 else { return nil }
            let type = row.text("type") ?? "", isKey = (row.integer("pk") ?? 0) > 0
            // With an index of its own, it was declared as `INTEGER PRIMARY KEY DESC`, which is not the rowid.
            let isRowID = isKey && keyLength == 1 && type.folded == "integer" && !relation.isWithoutRowID && !hasPrimaryIndex && relation.kind == .table
            // Any other key can have several rows with `NULL`: SQLite keeps that mistake for the sake of old files.
            let isNullable = !row.flag("notnull") && !isRowID && !(isKey && (relation.isWithoutRowID || relation.isStrict))
            let generated = hidden == 2 ? "Generated when it is read" : hidden == 3 ? "Generated and stored" : nil
            return ColumnInfo(name: name, typeName: type, kind: SQLiteDeclaredType.kind(type), isNullable: isNullable, defaultValue: row.text("dflt_value"),
                              isPrimaryKey: isKey, isGenerated: isRowID || generated != nil, comment: generated)
        }
    }

    private static func primaryKey(_ rows: [NamedRows.Row]) -> [String] {
        rows.compactMap { row in row.integer("pk").flatMap { position in position > 0 ? row.text("name").map { (position, $0) } : nil } }
            .sorted { $0.0 < $1.0 }.map(\.1)
    }

    private static func index(_ row: NamedRows.Row, columns: [NamedRows.Row], definitions: [Definition]) -> IndexInfo {
        let name = row.text("name") ?? ""
        let text = definitions.first { $0.type == "index" && $0.name.folded == name.folded }?.sql.flatMap(DefinitionText.index)
        let keys = columns.filter { $0.flag("key") }
        let names = keys.enumerated().map { position, column in
            column.text("name") ?? (column.integer("cid") == -1 ? "rowid" : text.flatMap { $0.terms.count == keys.count ? $0.terms[position] : nil } ?? "(expression)")
        }
        // Never `nil` for a partial index: its columns do not identify the rows that it leaves out.
        let predicate = row.flag("partial") ? text?.predicate ?? "only some rows" : nil
        return IndexInfo(name: name, columns: names, isUnique: row.flag("unique"), isPrimary: row.text("origin") == "pk", predicate: predicate)
    }

    /// A foreign key can leave out the columns when they are the primary key of the other table.
    private static func parentsWithoutColumns(_ rows: [NamedRows.Row]) -> [String] {
        var seen: Set<String> = []
        return rows.filter { $0["to"].isNull }.compactMap { $0.text("table") }.filter { seen.insert($0.folded).inserted }
    }

    private static func foreignKeys(_ rows: [NamedRows.Row], parentKeys: [String: [String]]) -> [ForeignKeyInfo] {
        let groups = Dictionary(grouping: rows) { $0.integer("id") ?? 0 }
        // SQLite lists them from the last one of the declaration to the first, and does not say their names.
        return groups.sorted { $0.key > $1.key }.enumerated().compactMap { position, group in
            let parts = group.value.sorted { ($0.integer("seq") ?? 0) < ($1.integer("seq") ?? 0) }
            guard let first = parts.first, let table = first.text("table") else { return nil }
            let named = parts.compactMap { $0.text("to") }
            return ForeignKeyInfo(name: "Foreign key \(position + 1)", columns: parts.compactMap { $0.text("from") }, target: ObjectRef(name: table),
                                  targetColumns: named.count == parts.count ? named : parentKeys[table.folded] ?? [],
                                  onUpdate: first.text("on_update"), onDelete: first.text("on_delete"))
        }
    }

    /// The table with its indexes and triggers, or the view with its triggers.
    private static func ddl(_ definitions: [Definition]) -> String? {
        let order = ["table": 0, "view": 0, "index": 1, "trigger": 2]
        let texts = definitions.enumerated().sorted { (order[$0.element.type] ?? 3, $0.offset) < (order[$1.element.type] ?? 3, $1.offset) }.compactMap { $0.element.sql }
        return texts.isEmpty ? nil : texts.map(DefinitionText.terminated).joined(separator: "\n\n")
    }
}

extension ColumnInfo {
    /// See `SQLiteCatalog.rowNumber`. The number of a row can change with `VACUUM`, so it is only good while the table is the same.
    var isRowNumber: Bool { comment == SQLiteCatalog.rowNumberNote }
}
