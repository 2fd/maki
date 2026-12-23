import Foundation

/// SQLite gives a type to each value, and not to each column. A literal must have the right one, because in a column without a type the
/// text `5` is not the number 5.
struct SQLiteWriter: SQLWriter {
    /// https://www.sqlite.org/lang_keywords.html
    func quotedIdentifier(_ name: String) -> String { quoted(name, with: "\"") }

    /// A statement ends at a zero byte, so a text with one is several.
    func textLiteral(_ text: String) -> String {
        let pieces = text.unicodeScalars.split(separator: "\0", omittingEmptySubsequences: false).map { piece in
            "'\(String(String.UnicodeScalarView(piece)).replacingScalars { $0 == "'" ? "''" : nil })'"
        }
        return pieces.count == 1 ? pieces[0] : "(\(pieces.joined(separator: " || char(0) || ")))"
    }

    func literal(_ value: DBValue, typeName: String, kind: ValueKind) throws -> String {
        switch value {
        case .null: return "NULL"
        case .bool(let flag): return flag ? "1" : "0"
        case .int(let number): return String(number)
        case .uint(let number):
            guard number <= UInt64(Int64.max) else { throw DBError.unsupported("SQLite cannot store \(number): its integers end at \(Int64.max).") }
            return String(number)
        case .double(let number): return try real(number)
        case .decimal(let text):
            // It may carry anything if the server is hostile.
            return NumberText.isSQLNumber(text) ? text : textLiteral(text)
        case .text(let text), .temporal(let text), .json(let text): return textLiteral(text)
        case .bytes(let data): return "X'\(data.hexString)'"
        }
    }

    /// With a point or an exponent, so that a column without a type keeps the class.
    private func real(_ number: Double) throws -> String {
        // SQLite stores it as NULL.
        guard !number.isNaN else { throw DBError.unsupported("SQLite cannot store NaN.") }
        guard number.isFinite else { return number < 0 ? "-9e999" : "9e999" }
        return number.description
    }

    func insertOfDefaults(into table: String) -> String { "INSERT INTO \(table) DEFAULT VALUES" }

    // MARK: Browsing

    /// `*` leaves the `rowid` out, and a row of a table without a key has nothing else to tell it from the others.
    func browsedColumns(_ columns: [ColumnInfo]) -> String {
        guard columns.contains(where: { SQLiteRowID.names.contains($0.name.lowercased()) }) else { return "*" }
        // Without the alias, SQLite can answer with the name of another column.
        return columns.map { quotedIdentifier($0.name) }.map { "\($0) AS \($0)" }.joined(separator: ", ")
    }

    // MARK: Filters

    /// D1 takes no longer pattern.
    private static let longestPattern = 50

    /// `LIKE` ignores the case of ASCII letters, as `lower` does.
    func match(_ name: String, contains value: String, _ place: TextPlace, isNegated: Bool) throws -> String {
        let escapes = value.unicodeScalars.count { "%_!".unicodeScalars.contains($0) }
        guard value.utf8.count + escapes + 2 > Self.longestPattern else { return try like(name, "LIKE", value, place, isNegated: isNegated) }
        let text = "lower(\(textLiteral(value)))", length = value.unicodeScalars.count
        return switch place {
        case .anywhere: "instr(lower(\(name)), \(text)) \(isNegated ? "=" : ">") 0"
        case .start: "lower(substr(\(name), 1, \(length))) \(isNegated ? "<>" : "=") \(text)"
        case .end: "lower(substr(\(name), -\(length))) \(isNegated ? "<>" : "=") \(text)"
        }
    }

    func comparableJSON(_ name: String, column: ColumnInfo) -> String? { nil }
    func comparableNumber(_ name: String, column: ColumnInfo) -> String? { nil }

    /// A column without a type can have the number 5 in one row and the text `5` in the next, and the grid shows both in the same way. The
    /// comparison with a `CAST` finds the two.
    func specialOperand(_ text: String, column: ColumnInfo) -> String? {
        guard SQLiteAffinity(typeName: column.typeName) == .none, column.kind != .binary, NumberText.isSQLNumber(text) else { return nil }
        return "CAST('\(text)' AS NUMERIC)"
    }

    var filterSyntax: RawFilter.Syntax {
        RawFilter.Syntax(hasBacktickNames: true, hasBracketNames: true, parameterMarks: ["?", ":", "@", "$", "#"])
    }
}

/// How SQLite calls the number of a row, which every table has unless it is `WITHOUT ROWID`. A column of the user with one of these names hides it.
public enum SQLiteRowID {
    /// In lowercase, in the order to prefer.
    public static let names = ["rowid", "_rowid_", "oid"]
}
