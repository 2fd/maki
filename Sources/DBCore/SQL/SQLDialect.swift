import Foundation

/// Quoting rules of each SQL engine. Every piece of user or server text that ends up in a statement goes through here.
///
/// The rules of each dialect are in its `SQLWriter`, in a file of its own.
public enum SQLDialect: String, Sendable, Hashable, Codable, CaseIterable {
    case postgres, mysql, sqlite, bigquery

    /// `nil` for engines that do not speak SQL.
    public init?(engine: Engine) {
        switch engine {
        case .postgres: self = .postgres
        case .mysql: self = .mysql
        case .sqlite: self = .sqlite
        case .bigquery: self = .bigquery
        case .redis, .memcached, .mongodb: return nil
        }
    }

    public var engine: Engine {
        switch self {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        }
    }

    var writer: any SQLWriter {
        switch self {
        case .postgres: PostgresWriter()
        case .mysql: MySQLWriter()
        case .sqlite: SQLiteWriter()
        case .bigquery: BigQueryWriter()
        }
    }

    public func quotedIdentifier(_ name: String) -> String { writer.quotedIdentifier(name) }

    /// `"schema"."table"`
    public func quotedName(of object: ObjectRef) -> String {
        [object.schema, object.name].compactMap { $0.map(quotedIdentifier) }.joined(separator: ".")
    }

    /// Safe whatever the value of `standard_conforming_strings` or `NO_BACKSLASH_ESCAPES`: quotes are always doubled.
    public func textLiteral(_ text: String) throws -> String { try writer.textLiteral(text) }

    /// `typeName` and `kind` describe the column the value is written to or compared with. They decide whether a number can go
    /// without quotes and which cast is needed.
    public func literal(_ value: DBValue, typeName: String = "", kind: ValueKind = .other) throws -> String {
        try writer.literal(value, typeName: typeName, kind: kind)
    }

    func literal(_ value: DBValue, for column: ColumnInfo) throws -> String {
        try literal(value, typeName: column.typeName, kind: column.kind)
    }

    static func isBitString(_ text: String) -> Bool { !text.isEmpty && text.unicodeScalars.allSatisfy { $0 == "0" || $0 == "1" } }

    /// `timestamp(3) with time zone` → `timestamp with time zone`
    static func baseType(_ typeName: String) -> String {
        var depth = 0
        let kept = typeName.lowercased().unicodeScalars.filter { scalar in
            if scalar == "(" { depth += 1 }
            defer { if scalar == ")" { depth -= 1 } }
            return depth == 0
        }
        return String(String.UnicodeScalarView(kept)).split(separator: " ").joined(separator: " ")
    }
}
