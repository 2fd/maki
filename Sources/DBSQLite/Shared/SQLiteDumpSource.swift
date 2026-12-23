import DBCore

/// The rows of one table for a copy, as statements that give each value as the text of a literal.
public struct SQLiteRowQuery: Sendable, Hashable {
    /// Quoted, as everything here.
    public let table: String
    public let columns: [String]
    /// What identifies a row, in order. Empty when nothing does, and then the rows cannot be read in parts.
    public let key: [String]
    /// The key is the number of the row (`rowid`), which is not in a column, and the copy has to know it.
    public var givesNumbers = false

    /// Every row, with the values as they are, and its number at the end if the copy needs it. Then they are in its order, as in a page: SQLite may
    /// prefer the one of an index.
    public var values: String {
        guard givesNumbers else { return "SELECT \(columns.joined(separator: ", ")) FROM \(table)" }
        return "SELECT \((columns + key).joined(separator: ", ")) FROM \(table) ORDER BY \(key.joined(separator: ", "))"
    }

    /// Up to `limit` rows, whose values are literals. The last ones of each row are not of the copy: they are its key, for the next page.
    /// - Parameters:
    ///   - last: The key of the last row of the page before, or `nil` for the first page.
    ///   - keepsBytes: See `SQLiteLiteral.expression`.
    public func page(after last: [String]?, limit: Int, keepsBytes: Bool = false) -> String {
        var sql = "SELECT \((columns + key).map { SQLiteLiteral.expression(of: $0, keepsBytes: keepsBytes) }.joined(separator: ", ")) FROM \(table)"
        guard !key.isEmpty else { return sql }
        let names = key.joined(separator: ", ")
        if let last { sql += " WHERE (\(names)) > (\(last.joined(separator: ", ")))" }
        return sql + " ORDER BY \(names) LIMIT \(limit)"
    }
}

/// Where `SQLiteScriptDumper` reads from.
public protocol SQLiteDumpSource: SQLiteReading {
    /// How many rows a page has.
    var rowsPerPage: Int { get async }
    /// Gives each row of the table to `body` once, with its values as literals, and stops when it throws. `number` is for a query that asks for it.
    func rows(of query: SQLiteRowQuery, _ body: SQLiteRowReader) async throws
}

public typealias SQLiteRowReader = @Sendable (_ literals: [String], _ number: String?) throws -> Void

extension SQLiteDumpSource {
    public var rowsPerPage: Int { get async { 500 } }

    /// In pages, by the key: each one is a request of its own, so what somebody changes between two of them can be in the copy or not (DMP-14).
    public func rows(of query: SQLiteRowQuery, _ body: SQLiteRowReader) async throws {
        let limit = max(1, await rowsPerPage)
        var last: [String]?
        while true {
            if Task.isCancelled { throw DBError.cancelled }
            func readPage(keepsBytes: Bool) async throws -> ResultSet {
                let results = try await read([query.page(after: last, limit: limit, keepsBytes: keepsBytes)])
                guard let page = results.first, results.count == 1 else { throw DBError.protocolViolation("The database gave no result.") }
                return page
            }
            var page = try await readPage(keepsBytes: false)
            // Either the text has this character, or something could not be sent.
            if page.rows.joined().contains(where: { $0.displayText?.unicodeScalars.contains("\u{FFFD}") == true }) { page = try await readPage(keepsBytes: true) }
            guard !page.isTruncated else { throw DBError.protocolViolation("The database cut the rows of \(query.table).") }
            for row in page.rows {
                let literals = row.compactMap { value in if case .text(let text) = value { text } else { nil } }
                // Every value is a text by now, also the ones that are `NULL` in the table.
                guard literals.count == query.columns.count + query.key.count else { throw DBError.protocolViolation("The database gave rows of another shape.") }
                let key = Array(literals.suffix(query.key.count))
                try body(Array(literals.prefix(query.columns.count)), query.givesNumbers ? key.first : nil)
                last = key
            }
            if query.key.isEmpty || page.rows.count < limit { return }
        }
    }
}
