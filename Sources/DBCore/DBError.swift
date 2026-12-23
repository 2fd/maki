import Foundation

/// Every error that crosses a module boundary. Messages must never contain credentials (CON-9).
public enum DBError: Error, Sendable, Hashable {
    /// Could not reach or authenticate with the server.
    case connection(String)
    case authentication(String)
    case tls(String)
    case tunnel(String)
    /// The server rejected the statement.
    case server(ServerError)
    /// The statement text could not be parsed. `position` is a UTF-16 offset in the statement.
    case syntax(message: String, position: Int?)
    case timeout(String)
    case cancelled
    /// The connection dropped after the statement was sent: it may or may not have run (ENG-4).
    case outcomeUnknown(String)
    case unsupported(String)
    /// A staged change did not touch exactly one row; everything was rolled back (DAT-5).
    case conflict(String)
    case protocolViolation(String)
    /// A local file could not be read or written.
    case file(String)
}

public struct ServerError: Error, Sendable, Hashable {
    public var message: String
    /// SQLSTATE, MySQL error number, Redis error prefix or MongoDB code name.
    public var code: String?
    public var detail: String?
    public var hint: String?
    /// UTF-16 offset in the statement, when the server reports it.
    public var position: Int?

    /// The `code` of a statement that had to only read, and that changed the database. The change is saved. Whoever runs statements of agents has to
    /// pause their access when it sees it (D1-2).
    public static let readChangedDatabase = "READ_CHANGED_DATABASE"

    public init(message: String, code: String? = nil, detail: String? = nil, hint: String? = nil, position: Int? = nil) {
        self.message = message
        self.code = code
        self.detail = detail
        self.hint = hint
        self.position = position
    }
}

extension DBError {
    /// The end of an `unsupported` that says what the rows of a table cost, instead of giving them. Asking for the same again is how the user says yes
    /// (BQ-5).
    public static let nothingRanYet = "Nothing ran yet: ask for it again to run it."
}

extension DBError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connection(let message), .authentication(let message), .tls(let message), .tunnel(let message),
             .timeout(let message), .outcomeUnknown(let message), .unsupported(let message), .conflict(let message),
             .protocolViolation(let message), .file(let message), .syntax(let message, _):
            message
        case .server(let error): error.code.map { "\(error.message) (\($0))" } ?? error.message
        case .cancelled: "Cancelled"
        }
    }
}
