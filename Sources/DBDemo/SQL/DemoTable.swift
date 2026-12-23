import DBCore
import Foundation

/// Column types of the demo shop and how each engine calls them.
enum DemoType {
    case bigInteger, integer, boolean, text, json, uuid, binary, date, timestamp
    case varchar(Int), char(Int), decimal(Int, Int)
    case enumeration(name: String, values: [String])

    func name(in dialect: SQLDialect) -> String {
        let isPostgres = dialect == .postgres
        return switch self {
        case .bigInteger: isPostgres ? "int8" : "bigint"
        case .integer: isPostgres ? "int4" : "int"
        case .boolean: isPostgres ? "bool" : "tinyint(1)"
        case .text: "text"
        case .json: isPostgres ? "jsonb" : "json"
        case .uuid: isPostgres ? "uuid" : "char(36)"
        case .binary: isPostgres ? "bytea" : "varbinary(255)"
        case .date: "date"
        case .timestamp: isPostgres ? "timestamptz" : "datetime"
        case .varchar(let length): "varchar(\(length))"
        case .char(let length): "char(\(length))"
        case .decimal(let precision, let scale): (isPostgres ? "numeric" : "decimal") + "(\(precision),\(scale))"
        case .enumeration(let name, let values): isPostgres ? name : "enum(" + values.map { "'\($0)'" }.joined(separator: ",") + ")"
        }
    }

    var kind: ValueKind {
        switch self {
        case .bigInteger, .integer: .integer
        case .boolean: .boolean
        case .text, .varchar, .char: .text
        case .json: .json
        case .uuid: .uuid
        case .binary: .binary
        case .date, .timestamp: .temporal
        case .decimal: .decimal
        case .enumeration: .enumeration
        }
    }

    var enumValues: [String] {
        if case .enumeration(_, let values) = self { values } else { [] }
    }
}

/// What an INSERT stores in a column that it leaves out.
enum DemoDefault: Sendable {
    case identity, now, uuid
    case value(DBValue)

    func sql(in dialect: SQLDialect) -> String? {
        switch self {
        // MySQL reports AUTO_INCREMENT apart from the default.
        case .identity: nil
        case .now: dialect == .postgres ? "now()" : "CURRENT_TIMESTAMP"
        case .uuid: dialect == .postgres ? "gen_random_uuid()" : "(uuid())"
        case .value(let value): try? dialect.literal(value)
        }
    }
}

struct DemoColumn: Sendable {
    let info: ColumnInfo
    let fallback: DemoDefault?

    init(_ name: String, _ type: DemoType, _ dialect: SQLDialect, isNullable: Bool = false, isPrimaryKey: Bool = false,
         default fallback: DemoDefault? = nil, comment: String? = nil) {
        let isGenerated = if case .identity? = fallback { true } else { false }
        info = ColumnInfo(name: name, typeName: type.name(in: dialect), kind: type.kind, isNullable: isNullable,
                          defaultValue: fallback?.sql(in: dialect), isPrimaryKey: isPrimaryKey, isGenerated: isGenerated,
                          enumValues: type.enumValues, comment: comment)
        self.fallback = fallback
    }
}

struct DemoTable: Sendable {
    struct View: Sendable {
        /// Shown in the DDL.
        let definition: String
        /// Computed on every read, so that it follows the changes to the tables.
        let rows: @Sendable (DemoDatabase) -> [ResultRow]
    }

    let ref: ObjectRef
    let comment: String?
    let columns: [DemoColumn]
    var indexes: [IndexInfo] = []
    var foreignKeys: [ForeignKeyInfo] = []
    var view: View?
    /// Empty for views.
    var rows: [ResultRow] = []
    var lastIdentity: Int64 = 0

    var columnInfos: [ColumnInfo] { columns.map(\.info) }
    var resultColumns: [ResultColumn] { columns.map { ResultColumn(name: $0.info.name, typeName: $0.info.typeName, kind: $0.info.kind) } }

    func position(of column: String) -> Int? { columns.firstIndex { $0.info.name == column } }
}
