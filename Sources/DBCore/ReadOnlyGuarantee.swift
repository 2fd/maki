/// Who makes sure that a read-only session changes nothing (D14).
public enum ReadOnlyGuarantee: Sendable, Hashable, Codable {
    /// The server refuses every change, and the session checked that it does.
    case server(reason: String)
    /// Only this app stops the changes. Also when the server may do it, but nobody could check it.
    case app(reason: String)
    /// The session is of a server that proves nothing, so it refuses every statement, also the ones that only read (RO-3).
    case nothingRuns(reason: String)

    /// For people, in one sentence. It never has names of servers, users or files.
    public var reason: String {
        switch self {
        case .server(let reason), .app(let reason), .nothingRuns(let reason): reason
        }
    }

    public var isByServer: Bool {
        switch self {
        case .server: true
        case .app, .nothingRuns: false
        }
    }

    /// What is true of every session that says nothing else.
    public static let unchecked = ReadOnlyGuarantee.app(reason: "This app blocks changes. It did not check whether the server does it too.")
}
