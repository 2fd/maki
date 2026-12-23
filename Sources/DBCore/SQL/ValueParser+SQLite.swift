import Foundation

/// SQLite takes almost anything in any column, and never says that it changed it: a number with too many digits is rounded, and `abc` stays
/// in a column of integers. So the mistakes that a server would catch are caught here.
extension ValueParser {
    static func parseForSQLite(_ text: String, for column: ColumnInfo) throws -> DBValue {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch column.kind {
        // The length of `VARCHAR(10)` means nothing here, and there is only one way to write each value of the other three: the one of its owner.
        case .text, .uuid, .enumeration, .array: return .text(text)
        case .other: return SQLiteAffinity(typeName: column.typeName) == .none ? free(text) : .text(text)
        case .integer, .decimal, .boolean, .temporal, .json, .binary: break
        }
        guard !trimmed.isEmpty else { throw problem(column.isNullable ? "Type a value, or set the field to NULL." : "Type a value.") }
        switch column.kind {
        case .integer:
            guard NumberText.isSQLNumber(trimmed), trimmed.unicodeScalars.allSatisfy({ $0.isASCIIDigit || $0 == "-" || $0 == "+" }) else {
                throw problem("“\(trimmed.excerpt)” is not a whole number.")
            }
            guard let number = Int64(trimmed) else { throw problem("\(trimmed.excerpt) is out of range. SQLite takes \(Int64.min) to \(Int64.max).") }
            return .int(number)
        case .decimal: return try decimal(trimmed)
        case .temporal: return .temporal(try temporal(trimmed, typeName: column.typeName))
        case .boolean:
            guard let flag = boolean(trimmed) else { throw problem("Type true or false.") }
            return .bool(flag)
        case .json: return .json(try json(trimmed))
        default:
            guard let data = hexadecimal(trimmed) else { throw problem("Type the bytes as hexadecimal, for example 0x1f8b.") }
            return .bytes(data)
        }
    }

    /// For a column without a type, which keeps the class of each value. What is written as SQLite shows a number is that number.
    private static func free(_ text: String) -> DBValue {
        if let number = Int64(text), String(number) == text { return .int(number) }
        if let number = Double(text), number.isFinite, number.description == text { return .double(number) }
        return hexadecimal(text).map(DBValue.bytes) ?? .text(text)
    }

    private static func decimal(_ text: String) throws -> DBValue {
        switch text.lowercased() {
        case "inf", "+inf", "infinity", "+infinity": return .double(.infinity)
        case "-inf", "-infinity": return .double(-.infinity)
        default: break
        }
        guard NumberText.isSQLNumber(text) else { throw problem("“\(text.excerpt)” is not a number.") }
        guard Int64(text) != nil || keepsDigits(text) else { throw problem("SQLite would round \(text.excerpt): it keeps about 15 digits of a number.") }
        return .decimal(text)
    }

    /// Whether the text and the `Double` that SQLite stores are the same number.
    private static func keepsDigits(_ text: String) -> Bool {
        guard let number = Double(text), number.isFinite else { return false }
        return significant(text) == significant(number.description)
    }

    /// `-012.50e3` as `125` and the power of ten of its last digit, `2`.
    private static func significant(_ text: String) -> (digits: String, exponent: Int) {
        let parts = text.lowercased().split(separator: "e", maxSplits: 1)
        let mantissa = parts[0].filter { $0 != "-" && $0 != "+" }.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let fraction = mantissa.count > 1 ? mantissa[1] : ""
        var digits = String((mantissa[0] + fraction).drop { $0 == "0" })
        guard !digits.isEmpty else { return ("0", 0) }
        // An exponent with more digits than an `Int` is of a number that is not finite, or that is zero.
        var exponent = (parts.count > 1 ? Int(parts[1]) ?? 0 : 0) - fraction.count
        while digits.last == "0" {
            digits.removeLast()
            exponent += 1
        }
        return (digits, exponent)
    }
}
