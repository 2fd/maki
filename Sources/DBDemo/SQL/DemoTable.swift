import DBCore
import Foundation

/// Column types of the demo shop and how each engine calls them.
enum DemoType {
    case bigInteger, integer, boolean, text, json, uuid, binary, date, timestamp
    case varchar(Int), char(Int), decimal(Int, Int)
    case enumeration(name: String, values: [String])

    func name(in dialect: SQLDialect) -> String {
        switch dialect {
        case .postgres: postgresName
        case .mysql: mysqlName
        case .sqlite: sqliteName
        case .bigquery: bigqueryName
        }
    }

    private var postgresName: String {
        switch self {
        case .bigInteger: "int8"
        case .integer: "int4"
        case .boolean: "bool"
        case .text: "text"
        case .json: "jsonb"
        case .uuid: "uuid"
        case .binary: "bytea"
        case .date: "date"
        case .timestamp: "timestamptz"
        case .varchar(let length): "varchar(\(length))"
        case .char(let length): "char(\(length))"
        case .decimal(let precision, let scale): "numeric(\(precision),\(scale))"
        case .enumeration(let name, _): name
        }
    }

    private var mysqlName: String {
        switch self {
        case .bigInteger: "bigint"
        case .integer: "int"
        case .boolean: "tinyint(1)"
        case .text: "text"
        case .json: "json"
        case .uuid: "char(36)"
        case .binary: "varbinary(255)"
        case .date: "date"
        case .timestamp: "datetime"
        case .varchar(let length): "varchar(\(length))"
        case .char(let length): "char(\(length))"
        case .decimal(let precision, let scale): "decimal(\(precision),\(scale))"
        case .enumeration(_, let values): "enum(" + values.map { "'\($0)'" }.joined(separator: ",") + ")"
        }
    }

    /// SQLite takes any name. These are the ones that people use.
    private var sqliteName: String {
        switch self {
        case .bigInteger, .integer: "INTEGER"
        case .boolean: "BOOLEAN"
        case .text, .uuid, .enumeration: "TEXT"
        case .json: "JSON"
        case .date: "DATE"
        case .timestamp: "DATETIME"
        case .varchar(let length): "VARCHAR(\(length))"
        case .char(let length): "CHAR(\(length))"
        case .binary: "BLOB"
        case .decimal(let precision, let scale): "DECIMAL(\(precision),\(scale))"
        }
    }

    private var bigqueryName: String {
        switch self {
        case .bigInteger, .integer: "INT64"
        case .boolean: "BOOL"
        case .text, .uuid, .varchar, .char, .enumeration: "STRING"
        case .json: "JSON"
        case .binary: "BYTES"
        case .date: "DATE"
        case .timestamp: "TIMESTAMP"
        case .decimal: "NUMERIC"
        }
    }

    func kind(in dialect: SQLDialect) -> ValueKind {
        // SQLite and BigQuery have neither of the two.
        if dialect == .sqlite || dialect == .bigquery, kind == .uuid || kind == .enumeration { return .text }
        return kind
    }

    private var kind: ValueKind {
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

    func enumValues(in dialect: SQLDialect) -> [String] {
        if case .enumeration(_, let values) = self, kind(in: dialect) == .enumeration { values } else { [] }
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
        case .now: Self.now(in: dialect)
        case .uuid: Self.uuid(in: dialect)
        case .value(let value): try? dialect.literal(value)
        }
    }

    private static func now(in dialect: SQLDialect) -> String {
        switch dialect {
        case .postgres: "now()"
        case .mysql, .sqlite, .bigquery: "CURRENT_TIMESTAMP"
        }
    }

    private static func uuid(in dialect: SQLDialect) -> String? {
        switch dialect {
        case .postgres: "gen_random_uuid()"
        case .mysql: "(uuid())"
        case .bigquery: "GENERATE_UUID()"
        case .sqlite: "(lower(hex(randomblob(16))))"
        }
    }
}

struct DemoColumn: Sendable {
    let info: ColumnInfo
    let fallback: DemoDefault?

    init(_ name: String, _ type: DemoType, _ dialect: SQLDialect, isNullable: Bool = false, isPrimaryKey: Bool = false,
         default fallback: DemoDefault? = nil, comment: String? = nil) {
        let isGenerated = if case .identity? = fallback { true } else { false }
        // BigQuery only takes note of its keys, and its tables are not edited (BQ-6).
        let hasKeys = dialect != .bigquery
        info = ColumnInfo(name: name, typeName: type.name(in: dialect), kind: type.kind(in: dialect), isNullable: isNullable,
                          defaultValue: fallback?.sql(in: dialect), isPrimaryKey: isPrimaryKey && hasKeys, isGenerated: isGenerated && hasKeys,
                          enumValues: type.enumValues(in: dialect), comment: dialect == .sqlite ? nil : comment)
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
