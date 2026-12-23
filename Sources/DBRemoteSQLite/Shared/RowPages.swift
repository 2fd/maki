import DBCore
import DBSQLite

/// The rows of a table for a copy, in parts that a service can give in one answer.
struct RowPages {
    let query: SQLiteRowQuery
    let cells: ExactCells

    init(_ query: SQLiteRowQuery) {
        self.query = query
        cells = ExactCells(columns: query.columns, key: query.key)
    }

    /// Without a key there is only one page, with every row.
    var isWhole: Bool { query.key.isEmpty }

    func sql(after last: [String]?, limit: Int, keepsBytes: Bool) -> String {
        let start = "SELECT \(cells.list(keepsBytes: keepsBytes)) FROM \(query.table)"
        guard !isWhole else { return start }
        let names = query.key.joined(separator: ", ")
        return start + (last.map { " WHERE (\(names)) > (\($0.joined(separator: ", ")))" } ?? "") + " ORDER BY \(names) LIMIT \(limit)"
    }
}

extension SQLiteRowQuery {
    func number(of row: ExactCells.Row) -> String? { givesNumbers ? row.key.first : nil }
}

extension ExactCells.Row {
    var literals: [String] { cells.map(\.literal) }
    /// A text has the character that takes the place of what JSON cannot carry. It can also be there because somebody wrote it.
    var mayHaveLostText: Bool {
        cells.contains { cell in if case .text(let text) = cell.value { text.unicodeScalars.contains("\u{FFFD}") } else { false } }
    }
}

/// How many rows to ask for: as many as fit in an answer that does not take long.
struct PageSize {
    private(set) var rows = 500
    let most: Int
    private static let goodBytes = 8_000_000

    init(most: Int) { self.most = most }

    mutating func adapt(bytes: Int, duration: Duration) {
        if bytes > Self.goodBytes || duration > .seconds(4) {
            rows = max(1, rows / 2)
        } else if bytes < Self.goodBytes / 4, duration < .seconds(1) {
            rows = min(most, rows * 2)
        }
    }

    /// - Returns: False if there is nothing smaller.
    mutating func shrink() -> Bool {
        guard rows > 1 else { return false }
        rows = max(1, rows / 5)
        return true
    }
}
