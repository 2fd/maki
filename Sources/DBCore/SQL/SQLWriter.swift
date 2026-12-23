import Foundation

/// How a dialect writes names, values, filters and changes. There is one for each dialect, and no rule passes from one to another: what a
/// dialect does not have throws `DBError.unsupported`.
protocol SQLWriter: Sendable {
    func quotedIdentifier(_ name: String) -> String
    func textLiteral(_ text: String) throws -> String
    /// See `SQLDialect.literal`.
    func literal(_ value: DBValue, typeName: String, kind: ValueKind) throws -> String

    /// Inserts a row that only has default values. `table` is quoted.
    func insertOfDefaults(into table: String) throws -> String

    /// What to select to see a table, usually `*`. `columns` can be empty.
    func browsedColumns(_ columns: [ColumnInfo]) -> String

    // MARK: Filters. A `name` is quoted.

    /// `name LIKE …`, without telling capitals from small letters. The value is what the user typed, and has no wildcards.
    func match(_ name: String, contains value: String, _ place: TextPlace, isNegated: Bool) throws -> String
    /// What takes the place of a JSON column in a comparison. `nil` if the column can be compared as it is.
    func comparableJSON(_ name: String, column: ColumnInfo) -> String?
    /// What takes the place of a column of numbers when a comparison would not find the ones that the grid shows.
    func comparableNumber(_ name: String, column: ColumnInfo) -> String?
    /// The other side of a comparison, for the columns where the text that the user typed has a meaning of its own. `nil` for the usual one.
    func specialOperand(_ text: String, column: ColumnInfo) throws -> String?
    /// How to read a `WHERE` typed by the user.
    var filterSyntax: RawFilter.Syntax { get }
}

/// Where in a text something is.
enum TextPlace { case anywhere, start, end }

extension SQLWriter {
    func browsedColumns(_ columns: [ColumnInfo]) -> String { "*" }

    /// A zero byte would end the statement early. No identifier can contain one, so the result just matches nothing.
    func quoted(_ name: String, with quote: Unicode.Scalar) -> String {
        let body = name.replacingScalars { $0 == quote ? "\(quote)\(quote)" : $0 == "\0" ? "\u{FFFD}" : nil }
        return "\(quote)\(body)\(quote)"
    }

    /// `subject LIKE '%value%' ESCAPE '!'`. In the value, `%`, `_` and `\` stand for themselves. `!` is the escape character because,
    /// unlike `\`, no setting of a server changes how a string with it is read.
    func like(_ subject: String, _ symbol: String, _ value: String, _ place: TextPlace, isNegated: Bool) throws -> String {
        let needsEscape = value.unicodeScalars.contains { $0 == "%" || $0 == "_" || $0 == "\\" }
        let body = needsEscape ? value.replacingScalars { "%_!".unicodeScalars.contains($0) ? "!\($0)" : nil } : value
        let pattern = try textLiteral((place == .start ? "" : "%") + body + (place == .end ? "" : "%"))
        return "\(subject) \(isNegated ? "NOT " : "")\(symbol) \(pattern)" + (needsEscape ? " ESCAPE '!'" : "")
    }
}
