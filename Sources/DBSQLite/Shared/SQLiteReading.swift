import DBCore

/// Runs the reads that the app itself writes, wherever the database is: `libsqlite3`, the API of D1 or Hrana.
public protocol SQLiteReading: Sendable {
    /// One result for each statement, in order, as close to one moment as the transport can. Each value has the storage class that SQLite
    /// gave it.
    func read(_ statements: [String]) async throws -> [ResultSet]
}

/// Reads rows by the names of their columns: a newer SQLite can add some to a PRAGMA.
struct NamedRows {
    struct Row {
        fileprivate let positions: [String: Int]
        fileprivate let values: ResultRow

        subscript(name: String) -> DBValue { positions[name].flatMap { $0 < values.count ? values[$0] : nil } ?? .null }

        /// What is always text in the schema: a file with something else in its place is damaged.
        func text(_ name: String) -> String? {
            switch self[name] {
            case .null: nil
            case .bytes(let data): String(decoding: data, as: UTF8.self)
            case let value: value.displayText
            }
        }

        /// A transport of JSON can give a whole number as a `double`.
        func integer(_ name: String) -> Int? { self[name].wholeNumber.flatMap { Int(exactly: $0) } }
        func flag(_ name: String) -> Bool { integer(name).map { $0 != 0 } ?? false }
    }

    let rows: [Row]

    init(_ result: ResultSet) {
        let positions = Dictionary(result.columns.enumerated().map { ($1.name, $0) }) { first, _ in first }
        rows = result.rows.map { Row(positions: positions, values: $0) }
    }
}

extension DBValue {
    var wholeNumber: Int64? {
        switch self {
        case .int(let number): number
        case .uint(let number): Int64(exactly: number)
        case .double(let number): Int64(exactly: number)
        case .bool(let flag): flag ? 1 : 0
        case .text(let text), .decimal(let text): Int64(text)
        case .null, .bytes, .temporal, .json: nil
        }
    }
}

extension SQLiteReading {
    /// The rows of each statement. A transport that answers something else is broken.
    func named(_ statements: [String]) async throws -> [[NamedRows.Row]] {
        guard !statements.isEmpty else { return [] }
        let results = try await read(statements)
        guard results.count == statements.count else { throw DBError.protocolViolation("The database gave \(results.count) results for \(statements.count) statements.") }
        return results.map { NamedRows($0).rows }
    }
}
