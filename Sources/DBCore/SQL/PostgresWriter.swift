import Foundation

struct PostgresWriter: SQLWriter {
    func quotedIdentifier(_ name: String) -> String { quoted(name, with: "\"") }

    func textLiteral(_ text: String) throws -> String {
        guard !text.containsScalar("\0") else { throw DBError.unsupported("PostgreSQL text cannot contain a zero byte.") }
        let body = text.replacingScalars { $0 == "'" ? "''" : $0 == "\\" ? "\\\\" : nil }
        return text.containsScalar("\\") ? "E'\(body)'" : "'\(body)'"
    }

    func literal(_ value: DBValue, typeName: String, kind: ValueKind) throws -> String {
        switch value {
        case .null:
            return "NULL"
        case .bool(let flag):
            if kind == .boolean || kind == .other { return flag ? "TRUE" : "FALSE" }
            return number(flag ? "1" : "0", typeName: typeName, kind: kind)
        case .double(let number) where !number.isFinite:
            return try textLiteral(number.isNaN ? "NaN" : number < 0 ? "-Infinity" : "Infinity") + "::float8"
        case .int, .uint, .double, .decimal:
            let text = value.displayText ?? ""
            // `decimal` may carry `NaN`, or anything else if the server is hostile.
            guard NumberText.isSQLNumber(text) else { return try textLiteral(text) }
            return number(text, typeName: typeName, kind: kind)
        case .text(let text), .temporal(let text), .json(let text):
            return try textLiteral(text) + cast(to: typeName)
        case .bytes(let data):
            // With E'' the backslash is read the same way under every server setting.
            return "E'\\\\x\(data.hexString)'::bytea"
        }
    }

    /// `text` must be a valid number.
    private func number(_ text: String, typeName: String, kind: ValueKind) -> String {
        // Without quotes, `text = 5` is an error.
        guard kind.isNumeric || kind == .other else { return "'\(text)'" }
        // `0.1` is numeric: a float4 column never equals it, and money has no numeric comparison.
        switch SQLDialect.baseType(typeName) {
        case "real", "float4": return "'\(text)'::real"
        case "money": return "'\(text)'::money"
        default: return text
        }
    }

    /// The type of a quoted literal comes from the column, except where the operator is ambiguous. Only known built-in names are used, and
    /// never a length: an explicit cast to `varchar(3)` or `bit` cuts the value without an error.
    private func cast(to typeName: String) -> String {
        let type = SQLDialect.baseType(typeName)
        return Self.castTypes.contains(type) ? "::\(type)" : ""
    }

    private static let castTypes: Set<String> = [
        "json", "jsonb", "uuid", "bytea", "date", "interval", "time", "timetz", "timestamp", "timestamptz",
        "time without time zone", "time with time zone", "timestamp without time zone", "timestamp with time zone",
    ]

    func insertOfDefaults(into table: String) -> String { "INSERT INTO \(table) DEFAULT VALUES" }

    // MARK: Filters

    /// There is no LIKE for other types.
    func match(_ name: String, contains value: String, _ place: TextPlace, isNegated: Bool) throws -> String {
        try like("\(name)::text", "ILIKE", value, place, isNegated: isNegated)
    }

    /// `json` has no equality at all.
    func comparableJSON(_ name: String, column: ColumnInfo) -> String? { column.typeName.lowercased() == "jsonb" ? nil : "\(name)::text" }

    func comparableNumber(_ name: String, column: ColumnInfo) -> String? { nil }

    func specialOperand(_ text: String, column: ColumnInfo) throws -> String? {
        guard column.kind == .decimal, ["nan", "infinity", "-infinity"].contains(text.lowercased()) else { return nil }
        return try textLiteral(text)
    }

    var filterSyntax: RawFilter.Syntax {
        RawFilter.Syntax(hasEscapeStrings: true, hasDollarQuotes: true, joinsStringsAcrossLines: true)
    }
}
