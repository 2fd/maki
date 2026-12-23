import Foundation

public enum ExportFormat: Sendable, Hashable {
    /// Cells with tabs, quotes or line breaks are quoted, which is how spreadsheets read pasted text.
    case tsv
    /// RFC 4180. NULL is an empty cell and an empty text is `""`.
    case csv
    /// Array of objects, one per line.
    case json
    /// One object per line.
    case jsonLines
    /// One `INSERT` per row.
    case insert(SQLDialect, table: ObjectRef)
    case markdown
    /// Aligned columns for a terminal. Control characters are escaped.
    case table
}

public struct ExportOptions: Sendable, Hashable {
    /// Only for `tsv` and `csv`.
    public var includesHeader: Bool
    /// Adds `'` to the cells of `tsv` and `csv` that a spreadsheet would run as a formula. Changes the data, so it is off by default.
    public var protectsFormulas: Bool
    public init(includesHeader: Bool = true, protectsFormulas: Bool = false) {
        self.includesHeader = includesHeader
        self.protectsFormulas = protectsFormulas
    }
}

/// Writes rows in one format (DAT-6). Call `begin`, then `write` for each row, then `finish`. Any `TextOutputStream` works as
/// the sink, so a large export does not need to fit in memory; only `table` keeps the rows, to measure them.
public struct ResultExporter: Sendable {
    private let format: ExportFormat
    private let options: ExportOptions
    private let columns: [ResultColumn]
    /// JSON object keys and SQL column names, ready to print.
    private let names: [String]
    private var rowCount = 0
    private var table: TextTable?

    public init(format: ExportFormat, columns: [ResultColumn], options: ExportOptions = ExportOptions()) {
        self.format = format
        self.columns = columns
        self.options = options
        switch format {
        case .json, .jsonLines: names = Self.uniqueNames(columns).map(JSONText.quoted)
        case .insert(let dialect, _): names = columns.map { dialect.quotedIdentifier($0.name) }
        case .tsv, .csv, .markdown, .table: names = columns.map(\.name)
        }
        if format == .table { table = TextTable(columns: columns) }
    }

    /// Whole result as text. Documents are exported as they are in the JSON formats.
    public static func string(from result: ResultSet, format: ExportFormat, options: ExportOptions = ExportOptions()) throws -> String {
        var exporter = ResultExporter(format: format, columns: result.columns, options: options)
        var output = ""
        exporter.begin(to: &output)
        for (index, row) in result.rows.enumerated() {
            let document = result.documents.flatMap { index < $0.count ? $0[index] : nil }
            try exporter.write(row, document: document, to: &output)
        }
        exporter.finish(to: &output)
        return output
    }

    public mutating func begin(to output: inout some TextOutputStream) {
        guard !columns.isEmpty else { return }
        switch format {
        case .tsv, .csv:
            if options.includesHeader { output.write(delimitedLine(names.map(DBValue.text))) }
        case .markdown:
            output.write("| \(names.map(Self.markdownCell).joined(separator: " | ")) |\n")
            output.write("| \(columns.map { $0.kind.isNumeric ? "---:" : "---" }.joined(separator: " | ")) |\n")
        case .json, .jsonLines, .insert, .table:
            break
        }
    }

    /// `document` replaces the row in the JSON formats: see `ResultSet.documents`. Rows shorter than the columns are filled with NULL.
    /// Throws only for `insert`, when a value cannot be written in that dialect.
    public mutating func write(_ row: ResultRow, document: String? = nil, to output: inout some TextOutputStream) throws {
        let values = columns.indices.map { $0 < row.count ? row[$0] : .null }
        switch format {
        case .tsv, .csv:
            if !values.isEmpty { output.write(delimitedLine(values)) }
        case .json:
            output.write((rowCount == 0 ? "[\n  " : ",\n  ") + jsonObject(values, document: document))
        case .jsonLines:
            output.write(jsonObject(values, document: document) + "\n")
        case .insert(let dialect, let object):
            guard !values.isEmpty else { return }
            let literals = try zip(columns, values).map { try dialect.literal($1, typeName: $0.typeName, kind: $0.kind) }
            output.write(SQLBuilder.insert(into: dialect.quotedName(of: object), columns: names, literals: literals) + ";\n")
        case .markdown:
            if !values.isEmpty { output.write("| \(values.map { Self.markdownCell($0.displayText ?? "NULL") }.joined(separator: " | ")) |\n") }
        case .table:
            table?.append(values)
        }
        rowCount += 1
    }

    public mutating func finish(to output: inout some TextOutputStream) {
        switch format {
        case .json: output.write(rowCount == 0 ? "[]\n" : "\n]\n")
        case .table: table?.write(to: &output)
        case .tsv, .csv, .jsonLines, .insert, .markdown: break
        }
    }

    // MARK: Delimited text

    private func delimitedLine(_ values: [DBValue]) -> String {
        let separator = format == .csv ? "," : "\t"
        return values.map(delimitedCell).joined(separator: separator) + (format == .csv ? "\r\n" : "\n")
    }

    private func delimitedCell(_ value: DBValue) -> String {
        guard var text = value.displayText else { return "" }
        if options.protectsFormulas, Self.isFormula(text) { text = "'" + text }
        let separator = UInt8(ascii: format == .csv ? "," : "\t")
        let needsQuotes = text.utf8.contains { $0 == separator || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }
        guard needsQuotes || (text.isEmpty && format == .csv) else { return text }
        return "\"" + text.replacingScalars { $0 == "\"" ? "\"\"" : nil } + "\""
    }

    /// OWASP list, with the full-width forms that Excel also accepts. A plain number is not a formula.
    private static func isFormula(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, "=+-@\t\r\n＝＋－＠".unicodeScalars.contains(first) else { return false }
        return !NumberText.isSQLNumber(text)
    }

    // MARK: JSON

    private func jsonObject(_ values: [DBValue], document: String?) -> String {
        if let document, let compact = try? JSONText.compact(document) { return compact }
        return "{" + zip(names, values).map { "\($0): \(Self.jsonValue($1))" }.joined(separator: ", ") + "}"
    }

    private static func jsonValue(_ value: DBValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .int, .uint, .double, .decimal:
            // `NaN`, `Infinity` and `007` are not JSON numbers: a string keeps them.
            let text = value.displayText ?? ""
            return NumberText.isJSONNumber(text) ? text : JSONText.quoted(text)
        case .json(let text): return (try? JSONText.compact(text)) ?? JSONText.quoted(text)
        case .text, .bytes, .temporal: return JSONText.quoted(value.displayText ?? "")
        }
    }

    /// `SELECT a.id, b.id` gives two columns with one name; an object needs different keys.
    private static func uniqueNames(_ columns: [ResultColumn]) -> [String] {
        let original = Set(columns.map(\.name))
        var used: Set<String> = []
        var nextNumber: [String: Int] = [:]
        return columns.map { column in
            guard !used.insert(column.name).inserted else { return column.name }
            var number = nextNumber[column.name] ?? 2
            while original.contains("\(column.name)_\(number)") || used.contains("\(column.name)_\(number)") { number += 1 }
            nextNumber[column.name] = number + 1
            used.insert("\(column.name)_\(number)")
            return "\(column.name)_\(number)"
        }
    }

    // MARK: Markdown

    private static func markdownCell(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingScalars { scalar in
            switch scalar {
            case "\n", "\r": "<br>"
            case "|", "\\", "<": "\\\(scalar)"
            default: nil
            }
        }
    }
}
