import DBCore
import Foundation
import Observation

/// One session with the server that opens when it is needed and opens again when it drops (ENG-4).
///
/// Every call goes through `read` or `write`. Only reads are repeated after a drop: a write may have reached the server.
@MainActor @Observable
final class SessionLink {
    enum Status: Equatable {
        case disconnected, connecting
        case connected(ServerInfo)
        case failed(Failure)
    }

    /// The database that a call needs. Names of tables do not say it, so the same call means other data after a change.
    enum Scope {
        case any
        /// Fails if the session is using another one.
        case database(String?)
    }

    private(set) var status = Status.disconnected
    /// The last server seen; it stays while the session is down.
    private(set) var server: ServerInfo?
    /// Who stops the changes, when the session is read-only (D14). `nil` until it is open.
    private(set) var guarantee: ReadOnlyGuarantee?
    /// What the server lets the user do in `database` (WIN-10). `nil` until it says it, and when it does not. Only for a link with `onAccess`.
    private(set) var access: UserAccess?
    /// The last session said that reading has a price, which the connection does not tell by itself (ATL-3).
    private(set) var chargesForReading = false
    /// Database (or Redis database number) in use. A new session goes back to it.
    private(set) var database: String?
    /// Where a session goes when nobody chose a database.
    private(set) var startingDatabase: String?
    /// Counts the sessions, to notice that there is another one.
    private(set) var sessionNumber = 0
    private var writes = 0

    @ObservationIgnored private var config: ConnectionConfig
    @ObservationIgnored private let provider: any SessionProviding
    @ObservationIgnored private var session: (any DatabaseSession)?
    @ObservationIgnored private var opening: Task<Opened, any Error>?
    @ObservationIgnored private var isClosed = false
    /// The settings changed while something was being saved, so the session ends right after that.
    @ObservationIgnored private var isOutdated = false
    /// Hears that the remembered database is gone, and then the session goes on where the connection starts. Without it the call fails
    /// instead: a statement must never run in another database than the one that its tab shows.
    @ObservationIgnored var onLostDatabase: (@MainActor (String) -> Void)?

    /// Hears each answer about `access`.
    @ObservationIgnored var onAccess: (@MainActor () -> Void)?
    @ObservationIgnored private var lastAccessQuestion = 0

    /// While it is true, the database cannot change.
    var isWriting: Bool { writes > 0 }

    /// - Parameter database: where to start, instead of the one of the connection.
    init(config: ConnectionConfig, provider: any SessionProviding, database: String? = nil) {
        self.config = config
        self.provider = provider
        self.database = database
    }

    /// Opens the session, unless there is one.
    func connect(in scope: Scope = .any) async throws { _ = try await ready(for: scope) }

    /// Runs something that is safe to repeat. If the connection dropped, it opens another one and tries once more.
    func read<Value: Sendable>(in scope: Scope = .any, _ body: @Sendable (any DatabaseSession) async throws -> Value) async throws -> Value {
        let session = try await ready(for: scope)
        do {
            return try await body(session)
        } catch DBError.connection(let message) {
            guard await releaseIfDead(session, message), !Task.isCancelled else { throw DBError.connection(message) }
        }
        return try await body(try await ready(for: scope))
    }

    /// Runs something that may change data. It is never repeated.
    func write<Value: Sendable>(in scope: Scope, _ body: @Sendable (any DatabaseSession) async throws -> Value) async throws -> Value {
        writes += 1
        defer {
            writes -= 1
            if isOutdated, !isWriting { disconnect() }
        }
        let session = try await ready(for: scope)
        do {
            let value = try await body(session)
            // The text of the user may have changed it, as `USE` does.
            // But not if the connection was edited meanwhile: that name belongs to the old one.
            if let current = await session.currentDatabase, self.session === session, current != database {
                database = current
                askForAccess()
            }
            return value
        } catch {
            switch error {
            case DBError.connection(let message), DBError.outcomeUnknown(let message): _ = await releaseIfDead(session, message)
            default: break
            }
            throw error
        }
    }

    /// False once that session dropped or was replaced: what a statement left in it is gone.
    func isOpen(sessionNumber number: Int) async -> Bool {
        guard let session, number == sessionNumber else { return false }
        return await session.isAlive && number == sessionNumber
    }

    func useDatabase(_ name: String) async throws {
        guard !isWriting else { throw DBError.unsupported("Changes are being saved. Wait until it finishes.") }
        try await read { try await $0.useDatabase(name) }
        database = name
        askForAccess()
    }

    /// Goes to the database of the window, if it can: a statement on its way or an open transaction keep the session where it is.
    func follow(_ name: String?) async {
        if session == nil, opening == nil { database = name } else if let name, name != database { try? await useDatabase(name) }
    }

    /// Before the first session: it will start where the last one of another window did. False if it is too late to say it.
    func start(in name: String?) -> Bool {
        guard session == nil, opening == nil, database == nil, !isClosed else { return false }
        (database, startingDatabase) = (name, name)
        return true
    }

    /// Takes the edited connection, and drops the session if it is not good for it any more.
    func use(_ new: ConnectionConfig) {
        let old = config
        config = new
        if (new.engine, new.endpoint, new.database) != (old.engine, old.endpoint, old.database) { (database, startingDatabase, server, chargesForReading) = (nil, nil, nil, false) }
        guard !new.canUseSession(of: old) else { return }
        // What is being saved in the same server may end well or badly, but not without an answer.
        if isWriting, new.isSameTarget(as: old) { isOutdated = true } else { disconnect() }
    }

    /// The session that is open is no good for the edited connection.
    func needsNewSession(for new: ConnectionConfig) -> Bool { (session != nil || opening != nil) && !new.canUseSession(of: config) }

    /// In some servers each database has its own permissions. Nobody waits for the answer.
    private func askForAccess() {
        access = nil
        lastAccessQuestion += 1
        guard onAccess != nil, let session else { return }
        Task { [weak self, number = lastAccessQuestion] in
            let found = try? await session.userAccess()
            guard let self, number == lastAccessQuestion, self.session === session else { return }
            access = found
            onAccess?()
        }
    }

    /// Drops the session. The next call opens another one.
    func disconnect() {
        opening?.cancel()
        (opening, isOutdated) = (nil, false)
        if let session { Task { await session.close() } }
        (session, guarantee) = (nil, nil)
        status = .disconnected
        askForAccess()
    }

    /// For good: later calls fail.
    func close() {
        isClosed = true
        disconnect()
    }

    // MARK: Opening

    private struct Opened: Sendable {
        let session: any DatabaseSession, server: ServerInfo, guarantee: ReadOnlyGuarantee?, chargesForReading: Bool, database: String?
        /// The one that was asked for, if it is gone.
        let lostDatabase: String?
    }

    private func ready(for scope: Scope) async throws -> any DatabaseSession {
        let session = try await openedSession()
        guard !Task.isCancelled else { throw DBError.cancelled }
        if case .database(let name) = scope, name != database {
            throw DBError.unsupported("This was for \(name.map { "the database “\($0)”" } ?? "no database"), and the session is in \(database.map { "“\($0)”" } ?? "none") now. Nothing was sent.")
        }
        return session
    }

    private func openedSession() async throws -> any DatabaseSession {
        guard !isClosed else { throw DBError.cancelled }
        if let session { return session }
        if let opening { return try await opening.value.session }
        status = .connecting
        let asked = database
        // A task of its own: whoever asked first may give up while others wait.
        let opening = Task { [provider, config, database, canStartOver = onLostDatabase != nil] in
            try await Self.open(config, database: database, canStartOver: canStartOver, with: provider)
        }
        self.opening = opening
        do {
            let opened = try await opening.value
            guard self.opening == opening else {
                Task { await opened.session.close() }
                throw DBError.cancelled
            }
            self.opening = nil
            session = opened.session
            sessionNumber += 1
            (server, guarantee, chargesForReading, database) = (opened.server, opened.guarantee, opened.chargesForReading, opened.database)
            if asked == nil || opened.lostDatabase != nil { startingDatabase = opened.database }
            status = .connected(opened.server)
            askForAccess()
            if let name = opened.lostDatabase { onLostDatabase?(name) }
            return opened.session
        } catch {
            if self.opening == opening {
                self.opening = nil
                status = .failed(Failure(error))
            }
            throw error
        }
    }

    private nonisolated static func open(_ config: ConnectionConfig, database: String?, canStartOver: Bool, with provider: any SessionProviding) async throws -> Opened {
        let purpose = SessionPurpose.interactive(readOnly: config.safeMode == .readOnly)
        var session = try await provider.openSession(for: config, purpose: purpose)
        var lostDatabase: String?
        do {
            if let database, await session.currentDatabase != database {
                do { try await session.useDatabase(database) } catch where canStartOver && error.isAboutDatabase {
                    lostDatabase = database
                    // In PostgreSQL every database needs its own connection, and the old one may be gone.
                    if await !session.isAlive {
                        await session.close()
                        session = try await provider.openSession(for: config, purpose: purpose)
                    }
                }
            }
            try Task.checkCancellation()
        } catch {
            await session.close()
            throw error
        }
        return Opened(session: session, server: await session.serverInfo, guarantee: purpose.isReadOnly ? await session.readOnlyGuarantee : nil,
                      chargesForReading: await session.chargesForReading, database: await session.currentDatabase, lostDatabase: lostDatabase)
    }

    /// True when the session is of no use any more.
    private func releaseIfDead(_ dead: any DatabaseSession, _ message: String) async -> Bool {
        guard await !dead.isAlive else { return false }
        if session === dead {
            (session, guarantee) = (nil, nil)
            status = .failed(Failure(message))
        }
        Task { await dead.close() }
        return true
    }
}

extension ConnectionConfig {
    /// The server enforces the read-only mode, so that needs another session too.
    fileprivate func canUseSession(of old: ConnectionConfig) -> Bool {
        isSameTarget(as: old) && hasSameLogin(as: old) && limits == old.limits && (safeMode == .readOnly) == (old.safeMode == .readOnly)
    }
}

private extension Error {
    /// The server does not have the database, or keeps this user out of it: 1049 and 1044 of MySQL, and SQLSTATE of PostgreSQL.
    var isAboutDatabase: Bool {
        guard case .server(let error)? = self as? DBError, let code = error.code else { return false }
        return ["1049", "1044", "3D000", "42501"].contains(code)
    }
}
