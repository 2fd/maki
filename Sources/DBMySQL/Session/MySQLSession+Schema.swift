import DBCore
import Foundation

extension MySQLSession {
    /// Rows of a query of the driver itself.
    func rows(_ sql: String) async throws -> [ResultRow] {
        try await send(sql, .introspection).first?.rows ?? []
    }

    private func isTable(_ object: ObjectRef, prefix: String = "") throws -> String {
        "\(prefix)TABLE_SCHEMA = \(try schemaExpression(object.schema)) AND \(prefix)TABLE_NAME = \(try SQLDialect.mysql.textLiteral(object.name))"
    }

    private func schemaExpression(_ schema: String?) throws -> String { try schema.map(SQLDialect.mysql.textLiteral) ?? "DATABASE()" }

    /// `body` for calls that only read the catalog.
    func reading<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        try await exclusively {
            try await ensureConnected()
            return try await body()
        }
    }

    // MARK: Databases

    private static let systemDatabases: Set = ["information_schema", "mysql", "performance_schema", "sys"]

    /// The ones of the server itself go last.
    public func listDatabases() async throws -> [String] {
        // Not from `information_schema`: Vitess lists the databases behind its keyspaces there.
        let names = try await reading { try await rows("SHOW DATABASES").compactMap { $0.first?.text } }
        let isSystem = { (name: String) in Self.systemDatabases.contains(name.lowercased()) }
        return names.filter { !isSystem($0) } + names.filter(isSystem)
    }

    public func useDatabase(_ name: String) async throws {
        try await reading {
            try checkCancellation()
            _ = try await send("USE \(SQLDialect.mysql.quotedIdentifier(name))", .protected)
            try await refreshState(announcing: false)
        }
    }

    public func listSchemas() async throws -> [String] { [] }

    // MARK: Objects

    public func listObjects(schema: String?) async throws -> [ObjectInfo] {
        let sql = """
            SELECT TABLE_NAME, TABLE_TYPE, TABLE_ROWS, DATA_LENGTH + INDEX_LENGTH, TABLE_COMMENT FROM information_schema.TABLES \
            WHERE TABLE_SCHEMA = \(try schemaExpression(schema)) ORDER BY TABLE_NAME
            """
        return try await reading { try await rows(sql) }.compactMap { row in
            guard row.count == 5, let name = row[0].text, let type = row[1].text, type != "SEQUENCE" else { return nil }
            let kind: ObjectKind = type.hasSuffix("VIEW") ? .view : .table
            // The comment of a view is the word VIEW, or the reason why it is broken.
            let comment = row[4].text.flatMap { $0.isEmpty || (kind == .view && $0 == "VIEW") ? nil : $0 }
            return ObjectInfo(ref: ObjectRef(schema: schema, name: name, kind: kind), estimatedRows: kind == .table ? row[2].count : nil,
                              sizeBytes: kind == .table ? row[3].count : nil, comment: comment)
        }
    }

    public func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        try await reading {
            let indexes = try await indexes(of: object)
            var columns = try await columns(of: object)
            let primaryKey = Set(indexes.first(where: \.isPrimary)?.columns ?? [])
            for index in columns.indices { columns[index].isPrimaryKey = primaryKey.contains(columns[index].name) }
            return ObjectStructure(ref: object, columns: columns, indexes: indexes, foreignKeys: try await foreignKeys(of: object),
                                   ddl: try await ddl(of: object), privileges: object.kind.isEditable ? try await privileges(on: object) : nil)
        }
    }

    /// Name and list. Empty when the server does not say.
    func columnPrivileges(on object: ObjectRef) async throws -> [ResultRow] {
        do { return try await rows("SELECT COLUMN_NAME, PRIVILEGES FROM information_schema.COLUMNS WHERE \(try isTable(object))") } catch DBError.server { return [] }
    }

    /// `isPrimaryKey` says whether the server marks the column `PRI`, which also covers a unique key that stands in for the primary one.
    private func columns(of object: ObjectRef) async throws -> [ColumnInfo] {
        let found = try await rows("""
            SELECT COLUMN_NAME, DATA_TYPE, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, COLUMN_KEY, EXTRA, COLUMN_COMMENT \
            FROM information_schema.COLUMNS WHERE \(try isTable(object)) ORDER BY ORDINAL_POSITION
            """)
        guard !found.isEmpty else {
            throw DBError.server(ServerError(message: "The table “\(object.qualifiedName)” does not exist.", code: "1146"))
        }
        let isMariaDB = serverInfo.product == "MariaDB"
        return found.compactMap { row in
            guard row.count == 8, let name = row[0].text, let type = row[1].text?.lowercased(), let fullType = row[2].text else { return nil }
            let kind = CatalogType.kind(type)
            let extra = row[6].text?.uppercased() ?? ""
            // `DEFAULT_GENERATED` only means that the default is an expression.
            let isGenerated = extra.contains("AUTO_INCREMENT") || ["VIRTUAL", "STORED", "PERSISTENT"].contains { extra.contains($0) }
            return ColumnInfo(name: name, typeName: kind == .enumeration ? type : fullType, kind: kind, isNullable: row[3].text == "YES",
                              defaultValue: row[4].text.flatMap { isMariaDB ? CatalogType.mariaDBDefault($0) : $0 }, isPrimaryKey: row[5].text == "PRI",
                              isGenerated: isGenerated, enumValues: kind == .enumeration ? CatalogType.enumValues(fullType) : [],
                              comment: row[7].text.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// Reads the columns by name, because `EXPRESSION` only exists in MySQL 8.
    private func indexes(of object: ObjectRef) async throws -> [IndexInfo] {
        let sql = "SELECT * FROM information_schema.STATISTICS WHERE \(try isTable(object)) ORDER BY INDEX_NAME, SEQ_IN_INDEX"
        guard let result = try await send(sql, .introspection).first else { return [] }
        let positions = Dictionary(result.columns.enumerated().map { ($1.name.uppercased(), $0) }) { first, _ in first }
        var indexes: [IndexInfo] = []
        for row in result.rows {
            func field(_ name: String) -> String? { positions[name].flatMap { row[$0].text } }
            guard let name = field("INDEX_NAME"), let column = field("COLUMN_NAME") ?? field("EXPRESSION").map({ $0.hasPrefix("(") ? $0 : "(\($0))" }) else { continue }
            if let last = indexes.indices.last, indexes[last].name == name {
                indexes[last].columns.append(column)
            } else {
                indexes.append(IndexInfo(name: name, columns: [column], isUnique: field("NON_UNIQUE") == "0", isPrimary: name == "PRIMARY",
                                         method: field("INDEX_TYPE")?.lowercased()))
            }
        }
        return indexes.filter(\.isPrimary) + indexes.filter { !$0.isPrimary }
    }

    /// Both sides of the join name the table: MySQL 5.7 opens every table of the server otherwise.
    private func foreignKeys(of object: ObjectRef) async throws -> [ForeignKeyInfo] {
        let found = try await rows("""
            SELECT k.CONSTRAINT_NAME, k.COLUMN_NAME, NULLIF(k.REFERENCED_TABLE_SCHEMA, k.TABLE_SCHEMA), k.REFERENCED_TABLE_NAME, \
            k.REFERENCED_COLUMN_NAME, r.UPDATE_RULE, r.DELETE_RULE FROM information_schema.KEY_COLUMN_USAGE k \
            JOIN information_schema.REFERENTIAL_CONSTRAINTS r ON r.CONSTRAINT_NAME = k.CONSTRAINT_NAME \
            AND r.CONSTRAINT_SCHEMA = \(try schemaExpression(object.schema)) AND r.TABLE_NAME = \(try SQLDialect.mysql.textLiteral(object.name)) \
            WHERE \(try isTable(object, prefix: "k.")) AND k.REFERENCED_TABLE_NAME IS NOT NULL ORDER BY k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """)
        var keys: [ForeignKeyInfo] = []
        for row in found {
            guard row.count == 7, let name = row[0].text, let column = row[1].text, let target = row[3].text, let targetColumn = row[4].text else { continue }
            if let last = keys.indices.last, keys[last].name == name {
                keys[last].columns.append(column)
                keys[last].targetColumns.append(targetColumn)
            } else {
                keys.append(ForeignKeyInfo(name: name, columns: [column], target: ObjectRef(schema: row[2].text ?? object.schema, name: target),
                                           targetColumns: [targetColumn], onUpdate: row[5].text, onDelete: row[6].text))
            }
        }
        return keys
    }

    /// `nil` when the user may not see it.
    private func ddl(of object: ObjectRef) async throws -> String? {
        do {
            let row = try await rows("SHOW CREATE \(object.kind == .view ? "VIEW" : "TABLE") \(SQLDialect.mysql.quotedName(of: object))").first
            return row.flatMap { $0.count > 1 ? $0[1].text : nil }
        } catch DBError.server {
            return nil
        }
    }

    // MARK: Rows

    private func knownColumns(of object: ObjectRef) async throws -> [ColumnInfo] {
        if let columns = columnCache[object] { return columns }
        let columns = try await columns(of: object)
        columnCache[object] = columns
        return columns
    }

    public func browse(_ request: BrowseRequest) async throws -> ResultSet {
        try await reading {
            let needsColumns = request.filter != .none || !request.sort.isEmpty
            let columns = needsColumns ? try await knownColumns(of: request.object) : []
            let sql = try SQLBuilder(dialect: .mysql).browse(request, columns: columns)
            return try await runGenerated(sql) ?? ResultSet()
        }
    }

    /// An estimate when the whole table is asked for and it is large (DAT-2).
    public func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await reading {
            let builder = SQLBuilder(dialect: .mysql)
            let columns = filter == .none ? [] : try await knownColumns(of: object)
            let sql = try builder.count(object, filter: filter, columns: columns)
            if object.kind == .table, sql == (try builder.count(object)) {
                let estimate = try await rows("SELECT TABLE_ROWS FROM information_schema.TABLES WHERE \(try isTable(object))").first?.first?.count
                if let estimate, estimate > tuning.exactCountLimit { return RowCount(value: estimate, isEstimate: true) }
            }
            guard let count = try await runGenerated(sql)?.rows.first?.first?.count else { throw WireReader.malformed }
            return RowCount(value: count, isEstimate: false)
        }
    }

    /// A failure may come from columns that changed, so they are read again the next time.
    private func runGenerated(_ sql: String) async throws -> ResultSet? {
        do { return try await run(sql, options: ExecuteOptions(), isGenerated: true).first } catch { columnCache = [:]; throw error }
    }
}

private extension DBValue {
    var count: Int? {
        switch self {
        case .int(let value): max(0, Int(clamping: value))
        case .uint(let value): Int(clamping: value)
        default: text.flatMap { Int($0) }.map { max(0, $0) }
        }
    }
}
