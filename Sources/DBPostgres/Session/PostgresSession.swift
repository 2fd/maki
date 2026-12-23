import DBCore
import DBNet
import Foundation

/// A session with PostgreSQL or a server that speaks its protocol.
///
/// Public calls run one at a time, in order. Each one runs in its own task: cancelling the caller asks the server to stop and
/// waits for its answer, so that the connection never loses its place in the protocol.
public actor PostgresSession: DatabaseSession {
    public nonisolated let engine = Engine.postgres
    public nonisolated let purpose: SessionPurpose

    let target: ConnectionTarget
    let tools: PostgresTools
    /// The last connection, even after it dropped. `nil` only until the first one works.
    var connection: PostgresConnection?
    var server = ServerIdentity(banner: "", reported: nil)
    var types = TypeCatalog()
    /// Shown with the next result.
    var pendingNotices: [String] = []
    private var database: String?
    private var isClosed = false
    private let turnstile = Turnstile()
    private var operation: Operation?
    private var lastID = 0

    /// What the current operation is waiting for, which decides how to interrupt it.
    var activity: Activity?
    var canceller: Task<Void, Never>?

    private enum Interruption { case cancelled, timedOut(Duration) }

    private struct Operation {
        let id: Int
        /// The first one wins.
        var interruption: Interruption?
    }

    enum Activity {
        case connecting(Task<ByteStream, any Error>)
        case loggingIn(ByteStream)
        case answering(id: Int, PostgresConnection, Interruptibility)
        /// Something apart from the server: reading a file, or a tool.
        case working(stop: @Sendable () -> Void)
    }

    enum Interruptibility {
        /// Ask the server to cancel, and wait for what it says.
        case cancelOnServer
        case disconnect
        /// Not worth interrupting, or not safe.
        case none
    }

    /// A connection unused for this long may be dead without a sign of it, for example after the Mac slept.
    var idleLimit = Duration.seconds(30)
    private static let probeLimit = Duration.seconds(5)

    // MARK: Connecting

    /// - Parameters:
    ///   - endpoint: Differs from the host of `config` when a tunnel is open.
    ///   - tlsServerName: Name for SNI and `verify-full`.
    ///   - connectTimeout: For the whole operation, login included.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                               connectTimeout: Duration) async throws -> PostgresSession {
        try await connect(config: config, purpose: purpose, endpoint: endpoint, tlsServerName: tlsServerName, connectTimeout: connectTimeout, tools: PostgresTools())
    }

    /// - Parameter tools: The programs that do the dumps.
    static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                        connectTimeout: Duration, tools: PostgresTools) async throws -> PostgresSession {
        let target = ConnectionTarget(config: config, endpoint: endpoint, tlsServerName: tlsServerName, connectTimeout: connectTimeout)
        let session = PostgresSession(target: target, purpose: purpose, tools: tools)
        try await session.perform { try await $0.open(database: config.database) }
        return session
    }

    private init(target: ConnectionTarget, purpose: SessionPurpose, tools: PostgresTools) {
        self.target = target
        self.purpose = purpose
        self.tools = tools
    }

    /// Replaces the current connection, once the new one works.
    private func open(database name: String?) async throws {
        let started = ContinuousClock.now
        let stream = try await openStream()
        let limit = Watchdog(target.connectTimeout - (.now - started), closing: stream)
        let candidate = PostgresConnection(stream: stream)
        do {
            try throwIfInterrupted()
            activity = .loggingIn(stream)
            defer { activity = nil }
            try await candidate.logIn(to: target, database: name)
            let (identity, current) = try await identify(candidate)
            if purpose.isReadOnly { try await prepareReadOnly(candidate) }
            guard !limit.hasFired, !isClosed else { throw DBError.connection("The connection is closed.") }
            let previous = connection
            (connection, server, database) = (candidate, identity, current ?? name ?? target.user)
            // OIDs of other databases mean other types.
            types = TypeCatalog()
            await previous?.terminate()
        } catch {
            candidate.close()
            try throwIfInterrupted()
            guard !limit.hasFired else { throw DBError.timeout("\(target.endpoint) accepted the connection but did not complete the login in time.") }
            throw error
        }
    }

    private func openStream() async throws -> ByteStream {
        try throwIfInterrupted()
        let connecting = Task { [target] in try await target.openStream() }
        activity = .connecting(connecting)
        defer { activity = nil }
        do {
            return try await connecting.value
        } catch {
            try throwIfInterrupted()
            throw error
        }
    }

    private func identify(_ connection: PostgresConnection) async throws -> (ServerIdentity, database: String?) {
        let query = try FrontendMessage.query("SELECT pg_catalog.version(), current_database()")
        let response = try await exchange(Request(query, interruptibility: .disconnect), on: connection)
        // The console of PgBouncer does not run it, but is still useful.
        let row = CatalogRow(values: response.results.first?.rows.first ?? [])
        return (ServerIdentity(banner: row.text(0) ?? "", reported: connection.serverVersion), row.text(1))
    }

    /// Makes sure that there is a connection to send a statement to. Only interactive sessions reconnect (ENG-4).
    func ready() async throws -> PostgresConnection {
        if let connection, connection.isOpen {
            if .now - connection.lastUsed < idleLimit { return try await speakingUTF8(connection) }
            if await answers(connection) { return try await speakingUTF8(connection) }
            try throwIfInterrupted()
        }
        let hadTransaction = connection.map { $0.transaction != .idle } ?? false
        connection = nil
        if hadTransaction {
            throw DBError.connection("The connection dropped and the server rolled back the open transaction. Start it again.")
        }
        guard case .interactive = purpose else { throw DBError.connection("The connection to the server dropped.") }
        try await open(database: database)
        pendingNotices.append("The connection had dropped and was opened again. Session settings and temporary tables were lost.")
        guard let connection else { throw DBError.connection("The connection is closed.") }
        return connection
    }

    private func answers(_ connection: PostgresConnection) async -> Bool {
        let limit = Watchdog(Self.probeLimit, closing: connection.stream)
        defer { withExtendedLifetime(limit) {} }
        let probe = Request(FrontendMessage.sync, interruptibility: .disconnect, expectsResult: false)
        return (try? await exchange(probe, on: connection)) != nil && connection.isOpen
    }

    /// Undoes a change of `client_encoding` by the user, because every text goes out as UTF-8.
    func speakingUTF8(_ connection: PostgresConnection) async throws -> PostgresConnection {
        if !connection.speaksUTF8, connection.transaction != .failed {
            _ = try await exchange(Request(try FrontendMessage.query("SET client_encoding TO 'UTF8'")), on: connection)
        }
        return connection
    }

    // MARK: Taking turns

    /// Runs `body` when the calls before it are done.
    func perform<Value: Sendable>(timeout: Duration? = nil, _ body: @escaping @Sendable (isolated PostgresSession) async throws -> Value) async throws -> Value {
        guard !isClosed else { throw DBError.connection("The session is closed.") }
        try await turnstile.enter()
        defer { turnstile.leave() }
        guard !isClosed else { throw DBError.connection("The session is closed.") }

        let id = nextID()
        operation = Operation(id: id)
        defer { operation = nil }
        let timer = timeout.map { limit in
            Task {
                do { try await Task.sleep(for: limit) } catch { return }
                interrupt(id, .timedOut(limit))
            }
        }
        defer { timer?.cancel() }
        let work = Task { try await body(self) }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            Task { await self.interrupt(id, .cancelled) }
        }
    }

    func nextID() -> Int {
        lastID += 1
        return lastID
    }

    private func interrupt(_ id: Int, _ reason: Interruption) {
        guard operation?.id == id, operation?.interruption == nil else { return }
        operation?.interruption = reason
        switch activity {
        case .connecting(let task): task.cancel()
        case .loggingIn(let stream): stream.close()
        case .answering(_, let connection, .disconnect): connection.close()
        case .answering(_, let connection, .cancelOnServer):
            // Without a key there is no way to stop the statement but to leave.
            if connection.backendKey == nil { connection.close() } else { stopOnServer() }
        case .working(let stop): stop()
        case .answering(_, _, .none), nil: break
        }
    }

    /// What to tell whoever called the current operation, once it was interrupted.
    var interruption: DBError? {
        switch operation?.interruption {
        case .cancelled: .cancelled
        case .timedOut(let limit): .timeout("The server did not finish in \(Self.describe(limit)).")
        case nil: nil
        }
    }

    func throwIfInterrupted() throws(DBError) {
        if let interruption { throw interruption }
    }

    /// Runs something that does not use the actor, and cancels it if the operation is interrupted.
    func work<Value: Sendable>(_ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try throwIfInterrupted()
        let work = Task.detached(operation: body)
        activity = .working { work.cancel() }
        defer { activity = nil }
        do {
            return try await work.value
        } catch {
            try throwIfInterrupted()
            throw error
        }
    }

    private static func describe(_ duration: Duration) -> String {
        let seconds = duration / .seconds(1)
        return seconds < 1 ? "\(Int(seconds * 1000)) ms" : seconds == seconds.rounded() ? "\(Int(seconds)) s" : "\(seconds) s"
    }

    // MARK: State

    public var serverInfo: ServerInfo { server.info }
    public var currentDatabase: String? { database }
    public var isAlive: Bool { !isClosed && connection?.isOpen == true }

    /// Stops the statement that is running and drops the ones that wait for their turn.
    public func cancel() async {
        turnstile.dismissWaiting(.cancelled)
        if let operation { interrupt(operation.id, .cancelled) }
    }

    /// Fails when the connection dropped: it does not open another one.
    public func ping() async throws {
        try await perform(timeout: .seconds(10)) { session in
            guard let connection = session.connection, connection.isOpen else { throw DBError.connection("The connection to the server dropped.") }
            _ = try await session.exchange(Request(FrontendMessage.sync, interruptibility: .disconnect, expectsResult: false), on: connection)
        }
    }

    /// A statement in progress is cancelled on the server.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        turnstile.dismissWaiting(.connection("The session is closed."))
        switch activity {
        case .connecting(let task): task.cancel()
        case .loggingIn(let stream): stream.close()
        case .answering(_, let connection, _): leave(connection)
        case .working(let stop):
            stop()
            if let connection { leave(connection) }
        case nil: await connection?.terminate()
        }
    }

    /// Closes it without waiting for what the server is doing, which stops too.
    private func leave(_ connection: PostgresConnection) {
        if let request = cancelRequest(for: connection) { Task { await request.send() } }
        connection.close()
    }

    /// `nil` if the server gave no key: then there is no way to stop a statement but to close the connection.
    func cancelRequest(for connection: PostgresConnection) -> CancelRequest? {
        connection.backendKey.map { CancelRequest(target: target, key: $0, isEncrypted: connection.stream.isEncrypted) }
    }

    /// PostgreSQL ties a connection to one database, so this opens another one. The current one stays if that fails.
    public func useDatabase(_ name: String) async throws {
        try await perform { try await $0.switchDatabase(to: name) }
    }

    private func switchDatabase(to name: String) async throws {
        guard name != database || !isAlive else { return }
        guard connection?.isOpen != true || connection?.transaction == .idle else {
            throw DBError.unsupported("There is an open transaction. Commit it or roll it back before changing the database.")
        }
        try await open(database: name)
    }
}
