import DBCore
import DBSQLite

/// Puts together what a cursor says about each of its steps.
struct StepReader {
    struct Step {
        var result = HranaResult()
        var error: HranaError?
        var hasEnded = false
    }

    /// `false` stops the cursor when the rows of a step pass its limit. What a statement changes is only done at its end, and the end of a cursor
    /// that is not read takes its transaction away.
    var readsToTheEnd = false
    var rowLimit: Int?
    /// About what the rows take in memory.
    var byteLimit = 512 << 20

    private(set) var steps: [Step] = []
    /// Some step ran.
    private(set) var hasBegun = false
    private(set) var wasStopped = false
    private(set) var isTooLarge = false
    private var bytes = 0

    /// - Parameter count: The steps of the batch.
    mutating func read(_ cursor: consuming HranaCursor, count: Int, isolation: isolated (any Actor)? = #isolation) async throws {
        steps = Array(repeating: Step(), count: count)
        var cursor = cursor, current = 0
        while let entry = try await cursor.next() {
            switch entry {
            case .start, .other: continue
            case .begin(let step, let columns):
                guard steps.indices.contains(step) else { throw HranaServer.unreadable }
                (current, hasBegun) = (step, true)
                steps[step].result.columns = columns
            case .row(let row):
                guard row.count == steps[current].result.columns.count else { throw HranaServer.unreadable }
                bytes += row.reduce(32) { $0 + 24 + $1.size }
                isTooLarge = isTooLarge || bytes > byteLimit
                if isTooLarge || rowLimit.map({ steps[current].result.rows.count >= $0 }) == true {
                    steps[current].result.isTruncated = true
                    if readsToTheEnd { continue }
                    return wasStopped = true
                }
                steps[current].result.rows.append(row)
            case .end(let affectedRows): (steps[current].result.affectedRows, steps[current].hasEnded) = (affectedRows, true)
            case .failure(let step, let error):
                guard steps.indices.contains(step) else { throw HranaServer.unreadable }
                (steps[step].error, hasBegun) = (error, true)
            case .fatal(let error): throw HranaFailure(kind: .doubtful, error: .server(ServerError(message: error.message.printable(limit: 2000), code: error.code)))
            }
        }
    }

    /// macOS does not notice every cut, but then the last step has no end.
    static let cut = HranaFailure(kind: .doubtful, error: .connection("The connection with the server was lost before the end of its answer."))
}

private extension DBValue {
    var size: Int {
        switch self {
        case .text(let text), .decimal(let text), .temporal(let text), .json(let text): text.utf8.count
        case .bytes(let data): data.count
        case .null, .bool, .int, .uint, .double: 0
        }
    }
}

extension HranaResult {
    func resultSet(duration: Duration = .zero) -> ResultSet {
        let columns = columns.enumerated().map { index, column in
            let kind = column.declaredType.map(SQLiteDeclaredType.kind) ?? SQLiteDeclaredType.kind(of: rows.lazy.map { $0[index] })
            return ResultColumn(name: column.name, typeName: column.declaredType ?? "", kind: kind)
        }
        let isInexact = rows.contains { $0.contains(HranaValue.notFinite) }
        return ResultSet(columns: columns, rows: rows, commandTag: columns.isEmpty ? "OK" : nil, duration: duration, isTruncated: isTruncated,
                         notices: isInexact ? ["The server does not say the sign of an infinite number. To see it, ask for its text, as in quote(price)."] : [], rowsRead: rowsRead)
    }
}
