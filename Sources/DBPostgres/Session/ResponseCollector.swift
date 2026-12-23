import DBCore
import Foundation

/// What one statement returned, before its types are resolved.
struct StatementResult {
    /// `nil` when the statement returns no rows by nature.
    var fields: [FieldDescription]?
    var rows: [ResultRow] = []
    var tag: String?
    var duration = Duration.zero
    var isTruncated = false
    var notices: [String] = []

    /// Rows changed by a write, from tags such as `INSERT 0 5` and `UPDATE 3`.
    var affectedRows: Int? {
        let words = (tag ?? "").split(separator: " ")
        guard let command = words.first, words.count > 1, let count = words.last.flatMap({ Int($0) }), count >= 0 else { return nil }
        switch command {
        case "INSERT", "UPDATE", "DELETE", "MERGE", "COPY": return count
        // `CREATE TABLE AS` reports the rows that it wrote.
        case "SELECT": return fields == nil ? count : nil
        default: return nil
        }
    }
}

/// Everything between a request and its ReadyForQuery.
struct Response {
    var results: [StatementResult] = []
    var error: ServerReport?
    var isEmptyQuery = false
    /// The text ran a `COPY` that moves data through the client.
    var hasClientCopy = false
}

/// Builds the response of one request from the messages of the server. It holds at most `rowLimit` rows per statement (ENG-5).
struct ResponseCollector {
    enum Step { case proceed, finished, reachedRowLimit, copyIn, copyOut }

    private(set) var response = Response()
    private let rowLimit: Int?
    private let types: TypeCatalog
    private var current = StatementResult()
    private var readings: [ValueReading?] = []
    private var started = ContinuousClock.now
    private var hiddenNotices = 0

    private static let maximumNotices = 200
    private static let maximumNoticeLength = 10_000
    private static let maximumResults = 100_000

    init(rowLimit: Int?, types: TypeCatalog) {
        self.rowLimit = rowLimit.map { max(0, $0) }
        self.types = types
    }

    mutating func take(_ message: BackendMessage) throws(DBError) -> Step {
        switch message {
        case .rowDescription(let fields):
            current.fields = fields
            readings = fields.map { $0.isBinary ? nil : types[$0.typeOID]?.reading ?? .text }
        case .dataRow(let body):
            return try row(body)
        case .commandComplete(let tag):
            guard response.results.count < Self.maximumResults else { throw .protocolViolation("The server sent too many results.") }
            current.tag = tag
            finishStatement()
        case .portalSuspended:
            finishTruncatedStatement()
        case .emptyQuery:
            response.isEmptyQuery = true
        case .error(let report):
            if response.error == nil { response.error = report }
        case .notice(let report):
            note(report.noticeText)
        case .notification(let channel, let payload):
            note("Notification on “\(channel)”: \(payload)")
        case .copyIn:
            response.hasClientCopy = true
            return .copyIn
        case .copyOut:
            response.hasClientCopy = true
            return .copyOut
        case .readyForQuery:
            closeNotices()
            return .finished
        case .copyData, .parameterStatus, .progress:
            break
        case .authentication, .backendKey:
            throw .protocolViolation("The server sent an unexpected message.")
        }
        return .proceed
    }

    private mutating func row(_ body: ArraySlice<UInt8>) throws(DBError) -> Step {
        guard current.fields != nil else { throw ByteReader.malformed }
        if let rowLimit, current.rows.count >= rowLimit {
            defer { current.isTruncated = true }
            return current.isTruncated ? .proceed : .reachedRowLimit
        }
        current.rows.append(try DataRow.read(body, columnCount: readings.count) { column, bytes in
            guard let bytes else { return .null }
            return readings[column]?.value(from: bytes) ?? .bytes(Data(bytes))
        })
        return .proceed
    }

    /// Ends the current statement with the rows that arrived, when the rest will not. Does nothing if it was already complete.
    mutating func finishTruncatedStatement() {
        guard current.fields != nil else { return }
        current.isTruncated = true
        finishStatement()
    }

    private mutating func finishStatement() {
        let now = ContinuousClock.now
        current.duration = now - started
        started = now
        response.results.append(current)
        current = StatementResult()
        readings = []
    }

    /// A loop that raises notices must not fill the memory.
    private mutating func note(_ text: String) {
        if current.notices.count < Self.maximumNotices { current.notices.append(String(text.prefix(Self.maximumNoticeLength))) } else { hiddenNotices += 1 }
    }

    /// Notices may still arrive after the last statement completed.
    private mutating func closeNotices() {
        guard let last = response.results.indices.last else { return }
        response.results[last].notices += current.notices
        if hiddenNotices > 0 { response.results[last].notices.append("… and \(hiddenNotices) more notices.") }
    }
}
