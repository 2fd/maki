import DBCore

/// What the catalog says about one relation.
struct Relation {
    /// The value is already a literal.
    typealias ForeignOption = (name: String, value: String)

    struct Column {
        var number: Int
        var info: ColumnInfo
        /// Declared on the column itself, not inherited from its domain.
        var isNotNull: Bool
        /// `a` always, `d` by default.
        var identity: String?
        /// `s` stored, `v` virtual.
        var generated: String?
        var collation: String?
        var foreignOptions: [ForeignOption] = []
    }

    struct Constraint {
        var name: String
        /// `p` primary key, `u` unique, `x` exclusion, `c` check, `f` foreign key.
        var kind: String
        var columns: [Int]
        var target: (oid: UInt32, ref: ObjectRef, columns: [Int])?
        var onUpdate: String?
        var onDelete: String?
        var definition: String
        var index: UInt32?
    }

    struct Index {
        var oid: UInt32
        var info: IndexInfo
        var definition: String
    }

    var oid: UInt32
    var ref: ObjectRef
    /// `r` table, `p` partitioned table, `v` view, `m` materialized view, `f` foreign table.
    var kind: String
    var persistence: String?
    var options: String?
    var partitionKey: String?
    var partitionBound: String?
    var parents: String?
    var comment: String?
    var columns: [Column] = []
    var constraints: [Constraint] = []
    var indexes: [Index] = []
    var foreignServer: String?
    var foreignOptions: [ForeignOption] = []
    var viewDefinition: String?
}

extension Relation {
    /// The statements that create the relation again: columns, constraints, indexes and comments. It leaves out what the
    /// Structure view does not show: triggers, rules, policies, privileges, owned sequences and tablespaces.
    func definition() throws -> String {
        var statements = [viewDefinition == nil ? tableStatement() : viewStatement()]
        if let bound = partitionBound, let parents {
            statements.append("ALTER TABLE ONLY \(parents) ATTACH PARTITION \(name) \(bound);")
        }
        let backing = Set(constraints.filter { ["p", "u", "x"].contains($0.kind) }.compactMap(\.index))
        statements += indexes.filter { !backing.contains($0.oid) }.map { "\($0.definition);" }
        statements += try comments()
        return statements.joined(separator: "\n\n")
    }

    private var name: String { SQLDialect.postgres.quotedName(of: ref) }

    private func viewStatement() -> String {
        let body = (viewDefinition ?? "").trimmingSuffix { $0.isWhitespace || $0 == ";" }
        let noun = kind == "m" ? "MATERIALIZED VIEW" : "VIEW"
        return "CREATE \(noun) \(name)\(options.map { " WITH (\($0))" } ?? "") AS\n\(body);"
    }

    private func tableStatement() -> String {
        let order = ["p": 0, "u": 1, "x": 2, "c": 3, "f": 4]
        let shown = constraints.filter { order[$0.kind] != nil }.sorted { (order[$0.kind] ?? 0, $0.name) < (order[$1.kind] ?? 0, $1.name) }
        let lines = columns.map(line) + shown.map { "CONSTRAINT \(SQLDialect.postgres.quotedIdentifier($0.name)) \($0.definition)" }
        let noun = kind == "f" ? "FOREIGN TABLE" : persistence == "u" ? "UNLOGGED TABLE" : persistence == "t" ? "TEMPORARY TABLE" : "TABLE"
        var text = "CREATE \(noun) \(name) (" + (lines.isEmpty ? "" : "\n    \(lines.joined(separator: ",\n    "))\n") + ")"
        if partitionBound == nil, let parents { text += "\nINHERITS (\(parents))" }
        if let partitionKey { text += "\nPARTITION BY \(partitionKey)" }
        if let foreignServer { text += "\nSERVER \(SQLDialect.postgres.quotedIdentifier(foreignServer))" }
        if !foreignOptions.isEmpty { text += "\n\(Self.clause(foreignOptions))" }
        if let options, !options.isEmpty { text += "\nWITH (\(options))" }
        return text + ";"
    }

    private static func clause(_ options: [ForeignOption]) -> String {
        "OPTIONS (\(options.map { "\(SQLDialect.postgres.quotedIdentifier($0.name)) \($0.value)" }.joined(separator: ", ")))"
    }

    private func line(_ column: Column) -> String {
        var parts = [SQLDialect.postgres.quotedIdentifier(column.info.name), column.info.typeName]
        // The grammar wants them before the collation.
        if !column.foreignOptions.isEmpty { parts.append(Self.clause(column.foreignOptions)) }
        if let collation = column.collation { parts.append("COLLATE \(collation)") }
        if let generated = column.generated {
            parts.append("GENERATED ALWAYS AS (\(column.info.defaultValue ?? ""))\(generated == "v" ? "" : " STORED")")
        } else if let identity = column.identity {
            parts.append("GENERATED \(identity == "a" ? "ALWAYS" : "BY DEFAULT") AS IDENTITY")
        } else if let value = column.info.defaultValue {
            parts.append("DEFAULT \(value)")
        }
        if column.isNotNull { parts.append("NOT NULL") }
        return parts.joined(separator: " ")
    }

    private func comments() throws -> [String] {
        let noun = switch kind {
        case "v": "VIEW"
        case "m": "MATERIALIZED VIEW"
        case "f": "FOREIGN TABLE"
        default: "TABLE"
        }
        let quote = SQLDialect.postgres.textLiteral
        return try (comment.map { ["COMMENT ON \(noun) \(name) IS \(try quote($0));"] } ?? []) + columns.compactMap { column in
            try column.info.comment.map { "COMMENT ON COLUMN \(name).\(SQLDialect.postgres.quotedIdentifier(column.info.name)) IS \(try quote($0));" }
        }
    }
}

private extension String {
    func trimmingSuffix(_ isUnwanted: (Character) -> Bool) -> String {
        guard let last = lastIndex(where: { !isUnwanted($0) }) else { return "" }
        return String(self[...last])
    }
}
