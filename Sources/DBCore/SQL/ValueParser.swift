import Foundation

/// Turns text typed by the user into a value for a column (DAT-4). It catches mistakes that have a clear message; the server
/// has the last word. NULL is not text: the caller sends `DBValue.null`.
public enum ValueParser {
    /// Throws `DBError.syntax` with a message for the user, or `DBError.unsupported` for a type whose values this app does not write.
    public static func parse(_ text: String, for column: ColumnInfo, dialect: SQLDialect) throws -> DBValue {
        switch dialect {
        case .postgres, .mysql: return try parseByType(text, for: column)
        case .bigquery:
            guard column.kind != .array else { throw DBError.unsupported("This app cannot write arrays for BigQuery.") }
            return try parseByType(text, for: column)
        case .sqlite: return try parseForSQLite(text, for: column)
        }
    }

    /// By the type of the column, which decides what the server stores. The names of the types of PostgreSQL, MySQL and BigQuery do not
    /// contradict each other.
    private static func parseByType(_ text: String, for column: ColumnInfo) throws -> DBValue {
        guard !text.containsScalar("\0") else { throw problem("The text contains a zero byte.") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, needsContent(column.kind) {
            throw problem(column.isNullable ? "Type a value, or set the field to NULL." : "Type a value.")
        }
        switch column.kind {
        case .other where ["bit", "bit varying"].contains(SQLDialect.baseType(column.typeName)):
            return try bits(trimmed)
        case .text, .other:
            return .text(try checkingLength(text, column))
        case .integer:
            return try integer(trimmed, typeName: column.typeName)
        case .decimal:
            let special = Double(trimmed.lowercased()).flatMap { $0.isFinite ? nil : $0 }
            if let special, SQLDialect.baseType(column.typeName) == "float64" { return .double(special) }
            let isPostgresFloat = ["numeric", "real", "double precision", "float4", "float8"].contains(SQLDialect.baseType(column.typeName))
            if isPostgresFloat, ["nan", "infinity", "-infinity"].contains(trimmed.lowercased()) { return .decimal(trimmed) }
            guard NumberText.isSQLNumber(trimmed) else { throw problem("“\(trimmed.excerpt)” is not a number.") }
            return .decimal(trimmed)
        case .boolean:
            guard let flag = boolean(trimmed) else { throw problem("Type true or false.") }
            return .bool(flag)
        case .temporal:
            return .temporal(try temporal(trimmed, typeName: column.typeName))
        case .json:
            return .json(try json(trimmed))
        case .binary:
            guard let data = hexadecimal(trimmed) else { throw problem("Type the bytes as hexadecimal, for example 0x1f8b.") }
            return .bytes(data)
        case .uuid:
            return .text(try uuid(trimmed))
        case .enumeration:
            return .text(try member(trimmed, of: column))
        case .array:
            guard isArrayLiteral(trimmed) else { throw problem("Type the array between braces, for example {a,b}.") }
            return .text(trimmed)
        }
    }

    static func boolean(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "t", "yes", "y", "on", "1": true
        case "false", "f", "no", "n", "off", "0": false
        default: nil
        }
    }

    static func bits(_ text: String) throws -> DBValue {
        guard SQLDialect.isBitString(text) else { throw problem("Type the bits as 0 and 1, for example 101.") }
        return .text(text)
    }

    /// `0x1f8b` or the Postgres form `\x1f8b`.
    static func hexadecimal(_ text: String) -> Data? {
        guard ["0x", "0X", "\\x"].contains(String(text.prefix(2))) else { return nil }
        return Data(hexDigits: text.scalars.dropFirst(2))
    }

    private static func needsContent(_ kind: ValueKind) -> Bool { ![.text, .other, .enumeration].contains(kind) }

    static func problem(_ message: String) -> DBError { .syntax(message: message, position: nil) }

    /// The same text, if it is JSON.
    static func json(_ text: String) throws -> String {
        do { _ = try JSONText.compact(text) } catch {
            let (line, character) = location(ofByte: error.offset, in: text)
            throw problem("The JSON is not valid (line \(line), character \(character)).")
        }
        return text
    }

    // MARK: Text

    private static func checkingLength(_ text: String, _ column: ColumnInfo) throws -> String {
        let type = column.typeName.lowercased()
        guard ["varchar", "char", "character varying", "character", "bpchar"].contains(SQLDialect.baseType(type)),
              let limit = type.split(separator: "(").last.flatMap({ Int($0.prefix { $0 != ")" }) }) else { return text }
        let length = text.unicodeScalars.count
        guard length <= limit else { throw problem("The text has \(length) characters and the limit is \(limit).") }
        return text
    }

    private static func member(_ text: String, of column: ColumnInfo) throws -> String {
        guard !column.enumValues.isEmpty else { return text }
        let isSet = SQLDialect.baseType(column.typeName) == "set"
        let parts = isSet ? text.split(separator: ",").map(String.init) : [text]
        guard let unknown = parts.first(where: { !column.enumValues.contains($0) }) else { return text }
        let shown = column.enumValues.prefix(8).joined(separator: ", ") + (column.enumValues.count > 8 ? ", …" : "")
        throw problem("“\(unknown.excerpt)” is not one of: \(shown).")
    }

    private static func uuid(_ text: String) throws -> String {
        let digits = Array(text.unicodeScalars.filter { !"{}-".unicodeScalars.contains($0) })
        guard digits.count == 32, digits.allSatisfy({ $0.hexDigitValue != nil }) else { throw problem("“\(text.excerpt)” is not a UUID.") }
        let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(digits[$0]) }
        return groups.joined(separator: "-").lowercased()
    }

    /// `{…}` with balanced braces, or the form with bounds, `[0:1]={…}`.
    private static func isArrayLiteral(_ text: String) -> Bool {
        var rest = text.scalars
        if rest.first == "[" {
            guard let equals = rest.firstIndex(of: "="), equals > rest.startIndex, rest[equals - 1] == "]" else { return false }
            rest = rest[(equals + 1)...]
        }
        guard rest.first == "{", rest.last == "}" else { return false }
        var depth = 0, isQuoted = false, isEscaped = false
        for (offset, scalar) in rest.enumerated() {
            if isEscaped { isEscaped = false; continue }
            switch scalar {
            case "\\": isEscaped = true
            case "\"": isQuoted.toggle()
            case "{" where !isQuoted: depth += 1
            case "}" where !isQuoted:
                depth -= 1
                if depth <= 0 { return depth == 0 && offset == rest.count - 1 }
            default: break
            }
        }
        return false
    }

    // MARK: Numbers

    private static func integer(_ text: String, typeName: String) throws -> DBValue {
        guard NumberText.isSQLNumber(text), text.unicodeScalars.allSatisfy({ $0.isASCIIDigit || $0 == "-" || $0 == "+" }) else {
            throw problem("“\(text.excerpt)” is not a whole number.")
        }
        let value: DBValue? = Int64(text).map(DBValue.int) ?? UInt64(text).map(DBValue.uint)
        let (minimum, maximum) = range(of: typeName)
        let isInRange = switch value {
        case .int(let number)?: number >= minimum && (number < 0 || UInt64(number) <= maximum)
        case .uint(let number)?: number <= maximum
        default: false
        }
        guard let value, isInRange else { throw problem("\(text.excerpt) is out of range. This column takes \(minimum) to \(maximum).") }
        return value
    }

    /// Unknown types get the widest range and the server decides.
    private static func range(of typeName: String) -> (minimum: Int64, maximum: UInt64) {
        let words = SQLDialect.baseType(typeName).split(separator: " ")
        let isUnsigned = words.contains("unsigned")
        let bits: Int
        switch words.first {
        case "tinyint": bits = 8
        case "smallint", "int2", "smallserial": bits = 16
        case "mediumint": bits = 24
        case "integer", "int", "int4", "serial": bits = 32
        case "bigint", "int8", "bigserial", "int64": bits = 64
        case "oid": return (0, UInt64(UInt32.max))
        default: return (.min, .max)
        }
        if isUnsigned { return (0, .max >> UInt64(64 - bits)) }
        return (.min >> Int64(64 - bits), .max >> UInt64(65 - bits))
    }

    // MARK: Dates

    /// Checks ISO dates and times. Other notations go to the server as long as they have digits.
    static func temporal(_ text: String, typeName: String) throws -> String {
        let keywords: Set = ["now", "today", "tomorrow", "yesterday", "infinity", "-infinity", "epoch", "allballs"]
        if keywords.contains(text.lowercased()) { return text }
        let type = SQLDialect.baseType(typeName)
        let isTime = type.hasPrefix("time") && !type.hasPrefix("timestamp")
        let example = isTime ? "14:30:00" : type == "date" ? "2026-03-31" : type.hasPrefix("interval") ? "2 days" : "2026-03-31 14:30:00"
        guard text.unicodeScalars.contains(where: \.isASCIIDigit) else { throw problem("“\(text.excerpt)” is not a valid value. Use the form \(example).") }
        if let match = text.wholeMatch(of: /(\d{4})-(\d{1,2})-(\d{1,2})(?:[T ](\d{1,2}):(\d{2})(?::(\d{2}))?.*)?/) {
            let (year, month, day) = (Int(match.1) ?? 0, Int(match.2) ?? 0, Int(match.3) ?? 0)
            // MySQL stores `0000-00-00`, and also dates without a day.
            guard month <= 12, day <= days(inMonth: month, year: year) else { throw problem("“\(match.1)-\(match.2)-\(match.3)” is not a date in the calendar.") }
            let (hour, minute, second) = (match.4.flatMap { Int($0) } ?? 0, match.5.flatMap { Int($0) } ?? 0, match.6.flatMap { Int($0) } ?? 0)
            guard hour <= 24, minute < 60, second <= 60 else { throw problem("The time is not valid. Use the form \(example).") }
        }
        return text
    }

    private static func days(inMonth month: Int, year: Int) -> Int {
        switch month {
        case 2: year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400)) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func location(ofByte offset: Int, in text: String) -> (line: Int, character: Int) {
        let before = String(decoding: text.utf8.prefix(offset), as: UTF8.self)
        let lines = before.split(separator: "\n", omittingEmptySubsequences: false)
        return (lines.count, (lines.last?.count ?? 0) + 1)
    }
}
