import DBCore
import Foundation

public enum HistoryOrigin: String, Sendable, Hashable, CaseIterable, Codable {
    case user, agent
}

public enum HistoryStatus: String, Sendable, Hashable, CaseIterable, Codable {
    case succeeded, failed, cancelled
    /// The user did not approve an agent request, or the request expired.
    case denied
    /// Refused by the read-only rules without asking the user (D4).
    case blocked
    /// The connection dropped after the statement was sent, or the app ended before the statement did.
    case outcomeUnknown
    /// Approved and not finished. Another entry with the same identifier replaces it at the end.
    case running
}

/// Only the text of a `statement` can be run again. The one of the others says what was asked, for people.
public enum HistoryKind: String, Sendable, Hashable, Codable, CaseIterable {
    case statement
    /// `makisql schema`.
    case schemaRequest
    /// Of a user or an agent (DMP-12). See `HistoryEntry.file`.
    case dump, restore
}

/// The file of a dump or a restore.
public struct HistoryFile: Sendable, Hashable {
    /// Where it was. It may be gone by now.
    public var path: String
    /// `nil` for a dump that did not end.
    public var bytes: Int64?
    public init(path: String, bytes: Int64? = nil) { self.path = path; self.bytes = bytes }
}

/// One executed or refused statement, dump or restore (QRY-4, SEC-3, DMP-12).
public struct HistoryEntry: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var date: Date
    public var connectionID: UUID?
    public var connectionName: String
    /// `nil` when the request named a connection that does not exist.
    public var engine: Engine?
    public var database: String?
    public var origin: HistoryOrigin
    public var kind: HistoryKind
    public var statement: String
    /// False when the store removed a secret from the statement or cut it. Such text must not be run again as it is.
    public internal(set) var isStatementComplete = true
    public var status: HistoryStatus
    public var duration: TimeInterval?
    /// Rows, documents or keys.
    public var rowCount: Int?
    public var errorMessage: String?
    /// Opaque extra data of agent requests. The store cannot redact it: it must not repeat the statement.
    public var details: Data?
    /// False for an agent request that ended without an answer of the user: refused, expired or withdrawn. Nothing limits how many of
    /// those a process can send, so `HistoryStore` keeps fewer of them.
    public var wasAnswered: Bool
    public var file: HistoryFile?

    public init(id: UUID = UUID(), date: Date = .now, connectionID: UUID?, connectionName: String, engine: Engine?, database: String? = nil,
                origin: HistoryOrigin, kind: HistoryKind = .statement, statement: String, status: HistoryStatus, duration: TimeInterval? = nil, rowCount: Int? = nil,
                errorMessage: String? = nil, details: Data? = nil, wasAnswered: Bool? = nil, file: HistoryFile? = nil) {
        self.id = id
        self.date = date
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.engine = engine
        self.database = database
        self.origin = origin
        self.kind = kind
        self.statement = statement
        self.status = status
        self.duration = duration
        self.rowCount = rowCount
        self.errorMessage = errorMessage
        self.details = details
        self.file = file
        self.wasAnswered = wasAnswered ?? (origin == .user || (status != .blocked && status != .cancelled))
    }
}

public struct HistoryFilter: Sendable, Hashable {
    /// Words that must all appear in the statement, the connection name or the database, in any order.
    public var text: String
    public var connectionID: UUID?
    public var origin: HistoryOrigin?
    public init(text: String = "", connectionID: UUID? = nil, origin: HistoryOrigin? = nil) {
        self.text = text
        self.connectionID = connectionID
        self.origin = origin
    }
}

public struct HistoryPage: Sendable, Hashable {
    /// Position after the last entry of a page. It stays valid when entries are added or deleted.
    public struct Cursor: Sendable, Hashable { let sequence: Int64 }

    /// Newest first.
    public var entries: [HistoryEntry]
    /// `nil` on the last page.
    public var next: Cursor?
}
