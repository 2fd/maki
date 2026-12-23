import Foundation

struct MySQLWriter: SQLWriter {
    func quotedIdentifier(_ name: String) -> String { quoted(name, with: "`") }

    func textLiteral(_ text: String) -> String {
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

    func literal(_ value: DBValue, typeName: String, kind: ValueKind) throws -> String {
        switch value {
        case .null:
            return "NULL"
        case .bool(let flag):
            return number(flag ? "1" : "0", kind: kind)
        case .double(let number) where !number.isFinite:
            throw DBError.unsupported("MySQL cannot store \(number).")
        case .int, .uint, .double, .decimal:
            let text = value.displayText ?? ""
            // `decimal` may carry anything if the server is hostile.
            guard NumberText.isSQLNumber(text) else { return textLiteral(text) }
            return number(text, kind: kind)
        case .text(let text) where SQLDialect.baseType(typeName) == "bit" && SQLDialect.isBitString(text):
            // A quoted 101 would store the characters.
            return "b'\(text)'"
        case .text(let text), .temporal(let text), .json(let text):
            return textLiteral(text)
        case .bytes(let data):
            return "X'\(data.hexString)'"
        }
    }

    /// `text` must be a valid number. Without quotes, `text = 5` compares as numbers and matches '5abc'.
    private func number(_ text: String, kind: ValueKind) -> String {
        kind.isNumeric || kind == .other || kind == .boolean ? text : "'\(text)'"
    }

    func insertOfDefaults(into table: String) -> String { "INSERT INTO \(table) () VALUES ()" }

    // MARK: Filters

    /// The default collations do not tell capitals from small letters.
    func match(_ name: String, contains value: String, _ place: TextPlace, isNegated: Bool) throws -> String {
        try like(name, "LIKE", value, place, isNegated: isNegated)
    }

    func comparableJSON(_ name: String, column: ColumnInfo) -> String? { "CAST(\(name) AS CHAR)" }

    /// MySQL widens a FLOAT to compare it, so 3.14 never equals the 3.14 that a column stores. As text the column has the digits
    /// that the grid shows, and MySQL compares a text with a number by value. `CAST(3.14 AS FLOAT)` fails before MySQL 8.0.17.
    func comparableNumber(_ name: String, column: ColumnInfo) -> String? {
        guard column.kind == .decimal, SQLDialect.baseType(column.typeName).split(separator: " ").first == "float" else { return nil }
        return "CONCAT(\(name))"
    }

    func specialOperand(_ text: String, column: ColumnInfo) throws -> String? {
        guard column.kind == .other, SQLDialect.baseType(column.typeName) == "bit" else { return nil }
        // As quoted text, MySQL compares the bits 101 as one hundred and one.
        return try literal(ValueParser.bits(text), typeName: column.typeName, kind: column.kind)
    }

    var filterSyntax: RawFilter.Syntax {
        RawFilter.Syntax(hasHashComments: true, stringsHaveBackslashes: true, hasBacktickNames: true)
    }
}
