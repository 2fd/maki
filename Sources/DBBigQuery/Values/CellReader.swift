import DBCore
import Foundation

/// Reads rows such as `{"f": [{"v": "1"}, {"v": null}, {"v": [{"v": {"f": […]}}]}]}`, whose values come in the order of the schema and as text.
enum CellReader {
    static let malformed = DBError.protocolViolation("BigQuery sent a row that does not match its columns.")

    static func row(_ raw: Any, _ fields: [Field]) throws(DBError) -> ResultRow {
        let cells = try cells(raw, fields)
        var row: ResultRow = []
        row.reserveCapacity(cells.count)
        for (cell, field) in zip(cells, fields) { row.append(try value(cell, field)) }
        return row
    }

    /// `nil` inside is `NULL`.
    private static func cells(_ raw: Any?, _ fields: [Field]) throws(DBError) -> [Any?] {
        guard let cells = (raw as? [String: Any])?["f"] as? [Any], cells.count == fields.count else { throw malformed }
        return cells.map(content)
    }

    private static func content(_ cell: Any) -> Any? {
        guard let value = (cell as? [String: Any])?["v"], !(value is NSNull) else { return nil }
        return value
    }

    /// Arrays and structs are JSON.
    static func value(_ raw: Any?, _ field: Field) throws(DBError) -> DBValue {
        guard let raw else { return .null }
        guard field.isRepeated || field.type == "STRUCT" else { return try scalar(raw, field) }
        var json = ""
        try write(raw, field, isElement: false, to: &json)
        return .json(json)
    }

    private static func scalar(_ raw: Any, _ field: Field) throws(DBError) -> DBValue {
        // Every value is a string. Something else is not one of these types.
        guard let text = raw as? String else { throw malformed }
        switch field.type {
        case "INT64": return Int64(text).map(DBValue.int) ?? .decimal(text)
        case "FLOAT64": return Double(text).map(DBValue.double) ?? .text(text)
        case "NUMERIC", "BIGNUMERIC": return .decimal(text)
        case "BOOL": return text.lowercased() == "true" ? .bool(true) : text.lowercased() == "false" ? .bool(false) : .text(text)
        case "BYTES": return Data(base64Encoded: text).map(DBValue.bytes) ?? .text(text)
        case "TIMESTAMP": return .temporal(TimestampText.string(text))
        case "DATE", "TIME", "DATETIME": return .temporal(text)
        case "JSON": return .json(text)
        case "RANGE" where field.element == "TIMESTAMP": return .text(TimestampText.range(text))
        default: return .text(text)
        }
    }

    // MARK: JSON

    /// It goes as deep as the type, which `Field` limits.
    private static func write(_ raw: Any?, _ field: Field, isElement: Bool, to json: inout String) throws(DBError) {
        guard let raw else { return json += "null" }
        if field.isRepeated, !isElement {
            guard let elements = raw as? [Any] else { throw malformed }
            json += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { json += ", " }
                try write(content(element), field, isElement: true, to: &json)
            }
            json += "]"
        } else if field.type == "STRUCT" {
            json += "{"
            for (index, (cell, part)) in zip(try cells(raw, field.fields), field.fields).enumerated() {
                if index > 0 { json += ", " }
                json += quoted(part.name) + ": "
                try write(cell, part, isElement: false, to: &json)
            }
            json += "}"
        } else {
            let value = try scalar(raw, field)
            // `NaN` and `-Infinity` are not numbers in JSON.
            if case .double(let number) = value, !number.isFinite, let text = raw as? String { json += quoted(text) } else { json += literal(value) }
        }
    }

    private static func literal(_ value: DBValue) -> String {
        switch value {
        case .null: "null"
        case .bool(let flag): flag ? "true" : "false"
        case .int(let number): String(number)
        case .double(let number): number.description
        // Only the digits of a number: a server that sends something else gets it back as text.
        case .decimal(let text) where text.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?/) != nil: text
        case .json(let text) where (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil: text
        case .bytes(let data): quoted(data.base64EncodedString())
        default: quoted(value.displayText ?? "")
        }
    }

    static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            // Some terminals obey the ones after 0x7F too.
            case "\0"..."\u{1F}", "\u{7F}"..."\u{9F}": result += "\\u00" + (scalar.value < 0x10 ? "0" : "") + String(scalar.value, radix: 16)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

/// The service sends microseconds since 1970, which keep every digit. People see what `CAST(t AS STRING)` shows.
enum TimestampText {
    static func string(_ text: String) -> String {
        if let microseconds = Int64(text) { return string(microseconds: microseconds) ?? text }
        // A number of seconds, from a service that does not know the format that was asked for.
        guard let seconds = Double(text), seconds.isFinite, abs(seconds) < 1e12 else { return text }
        return string(microseconds: Int64((seconds * 1_000_000).rounded())) ?? text
    }

    /// `[1704067200000000, UNBOUNDED)`
    static func range(_ text: String) -> String {
        guard text.hasPrefix("["), text.hasSuffix(")") else { return text }
        let ends = text.dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        return "[\(ends.map { Int64($0) == nil ? $0 : string($0) }.joined(separator: ", ")))"
    }

    /// `nil` outside of the years that BigQuery has. The days are of the Gregorian calendar, also before it existed.
    static func string(microseconds: Int64) -> String? {
        let (seconds, fraction) = divide(microseconds, 1_000_000), (days, second) = divide(seconds, 86_400)
        let (era, dayOfEra) = divide(days + 719_468, 146_097)
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100), shifted = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shifted + 2) / 5 + 1, month = shifted < 10 ? shifted + 3 : shifted - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        guard (1...9999).contains(year) else { return nil }
        let end = fraction == 0 ? "" : ".\(padded(fraction, 6))"
        return "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2)) \(padded(second / 3600, 2)):\(padded(second / 60 % 60, 2)):\(padded(second % 60, 2))\(end) UTC"
    }

    /// Rounds down, also below zero.
    private static func divide(_ value: Int64, _ divisor: Int64) -> (Int64, Int64) {
        let (quotient, remainder) = value.quotientAndRemainder(dividingBy: divisor)
        return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
    }

    private static func padded(_ value: Int64, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
}
