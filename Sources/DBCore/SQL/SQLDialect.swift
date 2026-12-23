import Foundation

/// Quoting rules of each SQL engine. Every piece of user or server text that ends up in a statement goes through here.
public enum SQLDialect: String, Sendable, Hashable, Codable, CaseIterable {
    case postgres, mysql

    /// `nil` for engines that do not speak SQL.
    public init?(engine: Engine) {
        switch engine {
        case .postgres: self = .postgres
        case .mysql: self = .mysql
        case .redis, .memcached, .mongodb: return nil
        }
    }

    public func quotedIdentifier(_ name: String) -> String {
        let quote: Unicode.Scalar = self == .postgres ? "\"" : "`"
        // A zero byte would end the statement early on the wire. No identifier can contain one, so the result just matches nothing.
        let body = name.replacingScalars { $0 == quote ? "\(quote)\(quote)" : $0 == "\0" ? "\u{FFFD}" : nil }
        return "\(quote)\(body)\(quote)"
    }

    /// `"schema"."table"`
    public func quotedName(of object: ObjectRef) -> String {
        [object.schema, object.name].compactMap { $0.map(quotedIdentifier) }.joined(separator: ".")
    }

    /// Safe whatever the value of `standard_conforming_strings` or `NO_BACKSLASH_ESCAPES`: quotes are always doubled.
    public func textLiteral(_ text: String) throws -> String {
        switch self {
        case .postgres:
            guard !text.containsScalar("\0") else { throw DBError.unsupported("PostgreSQL text cannot contain a zero byte.") }
            let body = text.replacingScalars { $0 == "'" ? "''" : $0 == "\\" ? "\\\\" : nil }
            return text.containsScalar("\\") ? "E'\(body)'" : "'\(body)'"
        case .mysql:
            let body = text.replacingScalars { scalar in
                switch scalar {
                case "'": "''"
                case "\\": "\\\\"
                case "\0": "\\0"
                case "\n": "\\n"
                case "\r": "\\r"
                case "\u{1A}": "\\Z"
                default: nil
                }
            }
            return "'\(body)'"
        }
    }

    /// `typeName` and `kind` describe the column the value is written to or compared with. They decide whether a number can go
    /// without quotes and which cast is needed.
    public func literal(_ value: DBValue, typeName: String = "", kind: ValueKind = .other) throws -> String {
        switch value {
        case .null:
            return "NULL"
        case .bool(let flag):
            if self == .postgres, kind == .boolean || kind == .other { return flag ? "TRUE" : "FALSE" }
            return numberLiteral(flag ? "1" : "0", typeName: typeName, kind: kind)
        case .double(let number) where !number.isFinite && self == .mysql:
            throw DBError.unsupported("MySQL cannot store \(number).")
        case .double(let number) where !number.isFinite:
            return try textLiteral(number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity") + "::float8"
        case .int, .uint, .double, .decimal:
            let text = value.displayText ?? ""
            // `decimal` may carry `NaN`, or anything else if the server is hostile.
            guard NumberText.isSQLNumber(text) else { return try textLiteral(text) }
            return numberLiteral(text, typeName: typeName, kind: kind)
        case .text(let text) where self == .mysql && Self.baseType(typeName) == "bit" && Self.isBitString(text):
            // A quoted 101 would store the characters.
            return "b'\(text)'"
        case .text(let text), .temporal(let text), .json(let text):
            return try textLiteral(text) + cast(to: typeName)
        case .bytes(let data):
            // With E'' the backslash is read the same way under every server setting.
            return self == .postgres ? "E'\\\\x\(data.hexString)'::bytea" : "X'\(data.hexString)'"
        }
    }

    static func isBitString(_ text: String) -> Bool { !text.isEmpty && text.unicodeScalars.allSatisfy { $0 == "0" || $0 == "1" } }

    func literal(_ value: DBValue, for column: ColumnInfo) throws -> String {
        try literal(value, typeName: column.typeName, kind: column.kind)
    }

    /// `text` must be a valid number.
    private func numberLiteral(_ text: String, typeName: String, kind: ValueKind) -> String {
        let isBare = kind.isNumeric || kind == .other || (kind == .boolean && self == .mysql)
        // Without quotes, `text = 5` is an error in Postgres, and in MySQL it compares as numbers and matches '5abc'.
        guard isBare else { return "'\(text)'" }
        guard self == .postgres else { return text }
        // `0.1` is numeric: a float4 column never equals it, and money has no numeric comparison.
        switch Self.baseType(typeName) {
        case "real", "float4": return "'\(text)'::real"
        case "money": return "'\(text)'::money"
        default: return text
        }
    }

    /// Postgres infers the type of a quoted literal from the column, except where the operator is ambiguous. Only known built-in
    /// names are used, and never a length: an explicit cast to `varchar(3)` or `bit` cuts the value without an error.
    private func cast(to typeName: String) -> String {
        guard self == .postgres else { return "" }
        let type = Self.baseType(typeName)
        return Self.castTypes.contains(type) ? "::\(type)" : ""
    }

    private static let castTypes: Set<String> = [
        "json", "jsonb", "uuid", "bytea", "date", "interval", "time", "timetz", "timestamp", "timestamptz",
        "time without time zone", "time with time zone", "timestamp without time zone", "timestamp with time zone",
    ]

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
