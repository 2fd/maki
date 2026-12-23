import DBCore
import Dispatch
import Foundation

/// Everything that was run, by the user or by agents. Secrets are removed before anything is written (CON-9).
public actor HistoryStore {
    /// A statement longer than this is stored cut.
    static let maximumStatementBytes = 64 * 1024
    /// Only this much of a statement is searched for secrets, which covers any agent request (SEC-4).
    static let maximumScannedBytes = 4 * 1024 * 1024
    private static let maximumErrorCharacters = 4_000
    private static let maximumPageSize = 1_000

    private let url: URL
    private let retentionLimit: Int
    private let unansweredRetentionLimit: Int
    private var opened: (connection: SQLiteConnection, hasFullTextSearch: Bool)?
    private let queue = DispatchSerialQueue(label: "\(AppIdentity.bundleIdentifier).history", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// The file is opened on first use.
    ///
    /// `retentionLimit` applies to what the user ran, and to each way in which agent requests end. So a burst of agent requests cannot
    /// push out the history of the user, and one that nobody has to approve cannot push out the record of what was approved (SEC-3).
    /// - Parameter unansweredRetentionLimit: for the requests that ended without an answer of the user, which cost nothing to send.
    public init(url: URL = StoreDatabase.defaultURL, retentionLimit: Int = 10_000, unansweredRetentionLimit: Int = 1_000) {
        self.url = url
        self.retentionLimit = max(1, retentionLimit)
        self.unansweredRetentionLimit = max(1, min(unansweredRetentionLimit, retentionLimit))
    }

    /// Takes the place of an entry with the same identifier. Returns the entry as it was stored.
    @discardableResult
    public func record(_ entry: HistoryEntry) throws -> HistoryEntry {
        let entry = Self.sanitized(entry)
        let database = try database().connection
        try database.transaction {
            try database.run("DELETE FROM history WHERE id = ?", [SQLiteValue(entry.id)])
            try database.run("""
                INSERT INTO history (id, date, connection_id, connection_name, engine, database_name, origin, statement,
                    is_statement_complete, status, duration, row_count, error_message, details, was_answered, kind, file_path, file_bytes)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [
                    SQLiteValue(entry.id), .real(entry.date.timeIntervalSinceReferenceDate), SQLiteValue(entry.connectionID),
                    .text(entry.connectionName), SQLiteValue(entry.engine?.rawValue), SQLiteValue(entry.database),
                    .text(entry.origin.rawValue), .text(entry.statement), .integer(entry.isStatementComplete ? 1 : 0),
                    .text(entry.status.rawValue), SQLiteValue(entry.duration), SQLiteValue(entry.rowCount),
                    SQLiteValue(entry.errorMessage), SQLiteValue(entry.details), .integer(entry.wasAnswered ? 1 : 0),
                    .text(entry.kind.rawValue), SQLiteValue(entry.file?.path), SQLiteValue(entry.file?.bytes.map { Int(clamping: $0) }),
                ])
            try forgetOldEntries(like: entry, in: database)
        }
        return entry
    }

    /// For what was running when the app ended without saying how. Call it once, before anything else runs.
    public func closeUnfinishedEntries(_ message: String) throws {
        try database().connection.run("UPDATE history SET status = ?, error_message = ? WHERE status = ?",
                                      [.text(HistoryStatus.outcomeUnknown.rawValue), .text(message), .text(HistoryStatus.running.rawValue)])
    }

    private func forgetOldEntries(like entry: HistoryEntry, in database: SQLiteConnection) throws {
        var group = "origin = ?", values = [SQLiteValue.text(entry.origin.rawValue)], limit = retentionLimit
        if entry.origin == .agent {
            group += " AND status = ? AND was_answered = ?"
            values += [.text(entry.status.rawValue), .integer(entry.wasAnswered ? 1 : 0)]
            if !entry.wasAnswered { limit = unansweredRetentionLimit }
        }
        try database.run("""
            DELETE FROM history WHERE \(group) AND seq <= (SELECT seq FROM history WHERE \(group) ORDER BY seq DESC LIMIT 1 OFFSET ?)
            """, values + values + [.integer(Int64(limit))])
    }

    public func page(matching filter: HistoryFilter = HistoryFilter(), after cursor: HistoryPage.Cursor? = nil, limit: Int = 100) throws -> HistoryPage {
        let (database, hasFullTextSearch) = try database()
        let limit = min(max(1, limit), Self.maximumPageSize)
        var conditions = ["1"], values: [SQLiteValue] = []
        if let cursor { conditions.append("seq < ?"); values.append(.integer(cursor.sequence)) }
        if let connectionID = filter.connectionID { conditions.append("connection_id = ?"); values.append(SQLiteValue(connectionID)) }
        if let origin = filter.origin { conditions.append("origin = ?"); values.append(.text(origin.rawValue)) }
        for term in Self.terms(in: filter.text) {
            if hasFullTextSearch, term.unicodeScalars.count >= 3 {
                conditions.append("seq IN (SELECT rowid FROM history_search WHERE history_search MATCH ?)")
                values.append(.text("\"\(term.replacing("\"", with: "\"\""))\""))
            } else {
                conditions.append(#"(statement LIKE ? ESCAPE '\' OR connection_name LIKE ? ESCAPE '\' OR database_name LIKE ? ESCAPE '\')"#)
                let escaped = term.replacing(#"\"#, with: #"\\"#).replacing("%", with: #"\%"#).replacing("_", with: #"\_"#)
                values += Array(repeating: .text("%\(escaped)%"), count: 3)
            }
        }
        values.append(.integer(Int64(limit + 1)))
        let rows = try database.query("""
            SELECT seq, id, date, connection_id, connection_name, engine, database_name, origin, statement, is_statement_complete,
                status, duration, row_count, error_message, details, was_answered, kind, file_path, file_bytes
            FROM history WHERE \(conditions.joined(separator: " AND ")) ORDER BY seq DESC LIMIT ?
            """, values) { (sequence: $0.integer(0), entry: Self.entry(from: $0)) }
        let visible = rows.prefix(limit)
        return HistoryPage(entries: visible.compactMap(\.entry),
                           next: rows.count > limit ? visible.last.map { .init(sequence: $0.sequence) } : nil)
    }

    public func delete(_ id: HistoryEntry.ID) throws {
        let database = try database().connection
        try database.run("DELETE FROM history WHERE id = ?", [SQLiteValue(id)])
        try database.discardLog()
    }

    /// Deletes every entry, or only those of one connection.
    public func clear(connectionID: UUID? = nil) throws {
        let (database, hasFullTextSearch) = try database()
        try StoreDatabase.deleteInBulk(database, hasFullTextSearch: hasFullTextSearch) {
            if let connectionID {
                try database.run("DELETE FROM history WHERE connection_id = ?", [SQLiteValue(connectionID)])
            } else {
                try database.run("DELETE FROM history")
            }
        }
        try database.discardLog()
    }

    // MARK: -

    private func database() throws -> (connection: SQLiteConnection, hasFullTextSearch: Bool) {
        if let opened {
            opened.connection.finishDiscardingLog()
            return opened
        }
        let connection = try StoreDatabase.open(at: url)
        let tables = try connection.query("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'history_search'") { $0.integer(0) }
        let result = (connection, tables != [0])
        opened = result
        return result
    }

    private static func sanitized(_ entry: HistoryEntry) -> HistoryEntry {
        var entry = entry
        let original = entry.statement
        let scanned = original.prefix(utf8Count: maximumScannedBytes)
        let error = entry.errorMessage.map { String($0.prefix(maximumErrorCharacters)) }
        let redaction = StatementRedactor.redact(scanned, error: error, engine: entry.engine)
        entry.statement = redaction.statement.prefix(utf8Count: maximumStatementBytes)
        entry.isStatementComplete = entry.statement == original
        // The error may quote a secret from the part that was not scanned.
        let isFullyScanned = scanned.utf8.count == original.utf8.count
        entry.errorMessage = isFullyScanned || error == nil ? redaction.error : StatementRedactor.marker
        if entry.connectionID == nil {
            // Then the requester wrote the name, and the message may repeat it.
            let redaction = StatementRedactor.redact(connectionName: entry.connectionName, error: entry.errorMessage)
            (entry.connectionName, entry.errorMessage) = (redaction.statement, redaction.error)
        }
        return entry
    }

    private static func terms(in text: String) -> [String] {
        text.prefix(1_000).replacing("\0", with: " ").split(whereSeparator: \.isWhitespace).prefix(16).map(String.init)
    }

    /// `nil` for a row that this app could not have written.
    private static func entry(from row: SQLiteRow) -> HistoryEntry? {
        guard let id = row.text(1).flatMap(UUID.init(uuidString:)), let date = row.real(2), date.isFinite, let connectionName = row.text(4),
              let origin = row.text(7).flatMap(HistoryOrigin.init(rawValue:)), let statement = row.text(8),
              let status = row.text(10).flatMap(HistoryStatus.init(rawValue:)) else { return nil }
        var entry = HistoryEntry(id: id, date: Date(timeIntervalSinceReferenceDate: date), connectionID: row.text(3).flatMap(UUID.init(uuidString:)),
                                 connectionName: connectionName, engine: row.text(5).flatMap(Engine.init(rawValue:)), database: row.text(6),
                                 origin: origin, statement: statement, status: status, duration: row.real(11), rowCount: row.int(12),
                                 errorMessage: row.text(13), details: row.blob(14), wasAnswered: row.integer(15) == 1)
        entry.isStatementComplete = row.integer(9) == 1
        entry.kind = row.text(16).flatMap(HistoryKind.init(rawValue:)) ?? .statement
        entry.file = row.text(17).map { HistoryFile(path: $0, bytes: row.int(18).map(Int64.init)) }
        return entry
    }
}

private extension String {
    /// The longest prefix that fits in `count` bytes without splitting a character.
    func prefix(utf8Count count: Int) -> String {
        guard utf8.count > count else { return self }
        var end = utf8.index(utf8.startIndex, offsetBy: count)
        while end > startIndex, end.samePosition(in: unicodeScalars) == nil { end = utf8.index(before: end) }
        return String(self[..<end])
    }
}
