import Foundation

struct BigQueryWriter: SQLWriter {
    /// A quoted name has the same escapes as a string, and none is made by writing the quote twice.
    /// https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/lexical#quoted_identifiers
    func quotedIdentifier(_ name: String) -> String { "`\(escaped(name, quote: "`", zero: "\u{FFFD}"))`" }

    func textLiteral(_ text: String) -> String { "'\(escaped(text, quote: "'", zero: "\\x00"))'" }

    private func escaped(_ text: String, quote: Unicode.Scalar, zero: String) -> String {
        text.replacingScalars { scalar in
            switch scalar {
            case quote: "\\\(quote)"
            case "\\": "\\\\"
            case "\n": "\\n"
            case "\r": "\\r"
            case "\0": zero
            default: nil
            }
        }
    }

    func literal(_ value: DBValue, typeName: String, kind: ValueKind) throws -> String {
        let type = SQLDialect.baseType(typeName)
        switch value {
        case .null: return "NULL"
        case .bool(let flag): return kind.isNumeric ? (flag ? "1" : "0") : kind == .text ? "'\(flag)'" : flag ? "TRUE" : "FALSE"
        case .double(let number) where !number.isFinite: return special(number.isNaN ? "nan" : number < 0 ? "-inf" : "inf")
        case .int, .uint, .double, .decimal:
            let text = value.displayText ?? ""
            // `decimal` may carry anything if the server is hostile.
            guard NumberText.isSQLNumber(text), kind.isNumeric || kind == .other else { return textLiteral(text) }
            return number(text, type: type)
        case .text(let text), .temporal(let text), .json(let text): return try typed(text, type: type)
        case .bytes(let data): return "FROM_HEX('\(data.hexString)')"
        }
    }

    /// `text` must be a valid number. As a plain literal, a number with a point has the 17 digits of a `FLOAT64`.
    private func number(_ text: String, type: String) -> String {
        switch type {
        case "numeric", "decimal": return "NUMERIC '\(text)'"
        case "bignumeric", "bigdecimal": return "BIGNUMERIC '\(text)'"
        default:
            let isWhole = text.unicodeScalars.allSatisfy { $0.isASCIIDigit || $0 == "-" || $0 == "+" }
            return isWhole && Int64(text) == nil ? "BIGNUMERIC '\(text)'" : text
        }
    }

    private func special(_ name: String) -> String { "CAST('\(name)' AS FLOAT64)" }

    /// No type of BigQuery other than `STRING` takes a string by itself, except next to a literal.
    private func typed(_ text: String, type: String) throws -> String {
        if type.hasPrefix("array") || type.hasPrefix("struct") || type.hasPrefix("record") || type.hasPrefix("range") {
            throw DBError.unsupported("This app cannot write values of the type \(type.uppercased().excerpt).")
        }
        return switch type {
        case "date", "datetime", "time", "timestamp", "json": "\(type.uppercased()) \(textLiteral(text))"
        case "interval": "CAST(\(textLiteral(text)) AS INTERVAL)"
        case "geography": "ST_GEOGFROMTEXT(\(textLiteral(text)))"
        default: textLiteral(text)
        }
    }

    /// Every column needs a name there.
    func insertOfDefaults(into table: String) throws -> String { throw DBError.unsupported("BigQuery cannot insert a row without values.") }

    // MARK: Filters

    /// `LIKE` tells capitals from small letters, and only takes strings. `CONTAINS_SUBSTR` takes any type.
    func match(_ name: String, contains value: String, _ place: TextPlace, isNegated: Bool) throws -> String {
        let text = textLiteral(value)
        let call = switch place {
        case .anywhere: "CONTAINS_SUBSTR(\(name), \(text))"
        case .start: "STARTS_WITH(LOWER(CAST(\(name) AS STRING)), LOWER(\(text)))"
        case .end: "ENDS_WITH(LOWER(CAST(\(name) AS STRING)), LOWER(\(text)))"
        }
        return isNegated ? "NOT \(call)" : call
    }

    /// `JSON` has no equality.
    func comparableJSON(_ name: String, column: ColumnInfo) -> String? { "TO_JSON_STRING(\(name))" }
    func comparableNumber(_ name: String, column: ColumnInfo) -> String? { nil }

    func specialOperand(_ text: String, column: ColumnInfo) throws -> String? {
        guard column.kind == .decimal, SQLDialect.baseType(column.typeName).hasPrefix("float") else { return nil }
        return switch text.lowercased() {
        case "nan": special("nan")
        case "inf", "infinity": special("inf")
        case "-inf", "-infinity": special("-inf")
        default: nil
        }
    }

    var filterSyntax: RawFilter.Syntax {
        RawFilter.Syntax(hasHashComments: true, stringsHaveBackslashes: true, hasBacktickNames: true, namesHaveBackslashes: true, hasTripleQuotes: true,
                         parameterMarks: ["?", "@"])
    }
}
