import DBCore
import DBSQLite
import Foundation

/// A list of columns whose values arrive as they are stored, through a JSON that has only one kind of number and rounds it, and that has
/// no infinity. Numbers come as text, and one more column says the class of each value.
///
/// It is for the statements that this app writes. What a person writes runs as it is (D1-3).
struct ExactCells {
    struct Cell {
        let value: DBValue
        /// It is a text for SQLite, also when `value` is made of bytes because they are not UTF-8.
        let isText: Bool

        /// As an SQL file has it.
        var literal: String {
            if case .bytes(let data) = value, isText { return SQLiteLiteral.text(encoded: data) }
            return SQLiteLiteral.text(value)
        }
    }

    struct Row {
        let cells: [Cell]
        /// Of the last row of a page, for the next one. As literals.
        let key: [String]
    }

    /// Quoted.
    let columns: [String]
    let key: [String]
    /// A function of SQLite takes at least 127 arguments, and D1 no more.
    private static let argumentsPerFunction = 120

    init(columns: [String], key: [String] = []) { self.columns = columns; self.key = key }

    /// How many columns the result has.
    var width: Int { columns.count + notes.count }

    /// - Parameters:
    ///   - keepsBytes: Every text comes as its bytes, for one that JSON could not carry.
    ///   - isNamed: The columns keep their names. An `ORDER BY` next to the list would then sort by the text of the numbers.
    func list(keepsBytes: Bool = false, isNamed: Bool = false) -> String {
        let values = columns.map { name in
            // Some server could end a text at its first zero.
            let text = keepsBytes ? "CAST(\(name) AS BLOB)" : "CASE WHEN instr(CAST(\(name) AS BLOB), X'00') > 0 THEN CAST(\(name) AS BLOB) ELSE \(name) END"
            return "CASE typeof(\(name)) WHEN 'integer' THEN quote(\(name)) WHEN 'real' THEN quote(\(name)) WHEN 'text' THEN \(text) ELSE \(name) END\(isNamed ? " AS \(name)" : "")"
        }
        return (values + notes).joined(separator: ", ")
    }

    private var notes: [String] {
        let notes = columns.map { "typeof(\($0))" } + key.map { SQLiteLiteral.expression(of: $0) }
        return stride(from: 0, to: notes.count, by: Self.argumentsPerFunction).map { start in
            "json_array(\(notes[start..<min(start + Self.argumentsPerFunction, notes.count)].joined(separator: ", ")))"
        }
    }

    func read(_ row: ResultRow) throws -> Row {
        guard row.count == width else { throw DBError.protocolViolation("The database gave rows of another shape.") }
        var notes: [String] = []
        for note in row[columns.count...] {
            guard case .text(let text) = note, let values = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) else { throw Self.unreadable }
            notes += values
        }
        guard notes.count == columns.count + key.count else { throw Self.unreadable }
        return Row(cells: try zip(row, notes).prefix(columns.count).map { try Self.cell($0, storage: $1) }, key: Array(notes[columns.count...]))
    }

    private static let unreadable = DBError.protocolViolation("The database did not say the types of its values.")

    private static func cell(_ value: DBValue, storage: String) throws -> Cell {
        switch (storage, value) {
        case ("null", .null): return Cell(value: .null, isText: false)
        case ("integer", .text(let text)):
            guard let number = Int64(text) else { throw unreadable }
            return Cell(value: .int(number), isText: false)
        case ("real", .text(let text)):
            guard let number = Double(text) else { throw unreadable }
            return Cell(value: .double(number), isText: false)
        case ("text", .text): return Cell(value: value, isText: true)
        case ("text", .bytes(let data)):
            return Cell(value: String(validating: data, as: UTF8.self).map(DBValue.text) ?? value, isText: true)
        case ("blob", .bytes): return Cell(value: value, isText: false)
        default: throw unreadable
        }
    }
}
