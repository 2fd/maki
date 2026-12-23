import DBCore
import Foundation

/// Some rows, and what comes with them: an answer of `jobs.query`, `jobs.getQueryResults` or `tabledata.list`.
struct ResultPage: Sendable {
    var job: JobReference?
    var isComplete: Bool
    var fields: [Field]
    var rows: [ResultRow]
    /// In the whole result.
    var totalRows: Int64?
    var next: String?
    var affectedRows: Int64?
    var statementType: String?
    var usage: DataUsage?
    /// Problems that did not stop the query.
    var warnings: [String]
    /// What the rows take, more or less.
    var size: Int

    /// - Parameter fields: when the answer does not have them.
    init(_ reply: Reply, fields known: [Field]? = nil) throws {
        job = JobReference(reply.object("jobReference"))
        isComplete = reply.flag("jobComplete")
        fields = try known ?? Field.list(reply.object("schema"))
        rows = []
        size = 0
        let raw = reply.list("rows")
        rows.reserveCapacity(raw.count)
        for row in raw {
            let row = try CellReader.row(row, fields)
            size += row.reduce(0) { $0 + $1.size }
            rows.append(row)
        }
        totalRows = reply.amount("totalRows")
        next = reply.text("pageToken").flatMap { $0.isEmpty ? nil : $0 }
        affectedRows = reply.amount("numDmlAffectedRows")
        statementType = reply.text("statementType")?.uppercased()
        usage = DataUsage(reply)
        warnings = reply.objects("errors").compactMap { $0.text("message") }.prefix(20).map { String($0.prefix(1000)) }
    }

    /// A statement of a script that gives no rows.
    init(_ statement: JobResource) {
        (job, isComplete, fields, rows, size) = (statement.reference, true, [], [], 0)
        (affectedRows, statementType, usage, warnings) = (statement.affectedRows, statement.statementType, statement.usage, [])
    }
}

/// What a query read, once it ran.
struct DataUsage: Sendable {
    let bytesRead: Int64
    let bytesBilled: Int64?
    let isFromCache: Bool

    init?(_ reply: Reply) {
        guard let bytes = reply.amount("totalBytesProcessed") else { return nil }
        isFromCache = reply.flag("cacheHit")
        (bytesRead, bytesBilled) = isFromCache ? (0, 0) : (bytes, reply.amount("totalBytesBilled"))
    }

    var notice: String? {
        if isFromCache { return "BigQuery answered from its cache, which is free." }
        guard bytesRead > 0 else { return nil }
        return "BigQuery read \(ByteText.size(bytesRead))" + (bytesBilled.map { " and charges for \(ByteText.size($0))." } ?? ". It did not say how much it charges.")
    }
}

/// Puts pages together until there is enough.
struct RowCollector {
    let limit: Int?
    let byteLimit: Int
    private(set) var rows: [ResultRow] = []
    private var size = 0
    /// There was no room for all of them.
    private(set) var isFull = false
    private var emptyPages = 0

    init(limit: Int?, byteLimit: Int) { (self.limit, self.byteLimit) = (limit.map { max(0, $0) }, byteLimit) }

    /// Rows to ask for. Every page has as many bytes as BigQuery wants, whatever this is.
    var wanted: Int { min(limit.map { $0 - rows.count } ?? .max, 20_000) }

    /// - Returns: The page to ask for, or `nil` at the end.
    mutating func add(_ page: ResultPage) throws(DBError) -> String? {
        let room = limit.map { $0 - rows.count } ?? .max
        for row in page.rows.prefix(room) {
            size += row.reduce(0) { $0 + $1.size }
            // The first one always enters, or whoever asks for the rest would never go on.
            guard size <= byteLimit || rows.isEmpty else { isFull = true; return nil }
            rows.append(row)
        }
        guard let next = page.next, limit.map({ rows.count < $0 }) ?? true else { return nil }
        // BigQuery can send one with nothing, but not for ever.
        emptyPages = page.rows.isEmpty ? emptyPages + 1 : 0
        guard emptyPages < 100 else { throw .protocolViolation("BigQuery sends pages without rows, and never the last one.") }
        return next
    }

    /// There are rows that nobody asked for, or that do not fit.
    func isTruncated(of last: ResultPage, from offset: Int = 0) -> Bool {
        isFull || last.next != nil || last.totalRows.map { $0 > Int64(offset) + Int64(rows.count) } == true
    }

    var notice: String? { isFull ? "The result is larger than \(ByteText.size(Int64(byteLimit))), so the app stopped reading it." : nil }
}

private extension DBValue {
    var size: Int {
        let content = switch self {
        case .null, .bool, .int, .uint, .double: 0
        case .decimal(let text), .text(let text), .temporal(let text), .json(let text): text.utf8.count
        case .bytes(let data): data.count
        }
        return content + 32
    }
}
