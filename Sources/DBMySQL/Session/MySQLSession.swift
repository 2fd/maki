import DBCore
import DBLanguage
import DBNet
import Foundation

/// A session with MySQL or a server that speaks its protocol: MariaDB, Aurora, TiDB, Vitess.
public actor MySQLSession: DatabaseSession {
    public nonisolated let engine = Engine.mysql
    public nonisolated let purpose: SessionPurpose
    public private(set) var serverInfo: ServerInfo
    public private(set) var currentDatabase: String?

    nonisolated let settings: LinkSettings
    nonisolated let tuning: Tuning
    private let calls = CallQueue()
    var link: MySQLLink
    /// Identifier for `KILL QUERY`.
    private var connectionID: UInt64
    private var running: Interruption?
    private var reconnection: Task<Replacement, any Error>?
    /// Set by `cancel` for the call in progress, which may be between two statements.
    private var isCancelRequested = false
    private var isClosed = false
    /// Between calls. The transactions that the driver opens end within a call.
    private var hasOpenTransaction = false
    /// The server said that a transaction of this session was read-only. Each statement checks it again.
    private var confirmsReadOnly = false
    /// What the user should know about the session, shown with the next result.
    private var pendingNotices: [String] = []
    /// Columns of browsed tables, to type filter values. Emptied when anything may have changed them.
    var columnCache: [ObjectRef: [ColumnInfo]] = [:]
    /// What the user can do, as that connection said it.
    var knownGrants: (link: ObjectIdentifier, grants: Grants?)?
    var hasTimeLimit = true
    var currentTimeLimit: Duration?
    /// Bytes of the largest message that the server takes (`max_allowed_packet`), when it says so.
    private(set) var messageLimit: Int?

    struct Tuning: Sendable {
        var limits = ResultLimits()
        var pace = Interruption.Pace()
        /// Tables with more rows than this, by the estimate of the server, are not counted (DAT-2).
        var exactCountLimit = 1_000_000
        /// A connection unused for this long may be dead without a sign of it: the Mac slept, or a firewall forgot it.
        var idleLimit = Duration.seconds(30)
        var probeLimit = Duration.seconds(5)
        /// Bytes of a row in a dump. In an `INSERT` it takes about the double at most, and still fits in what this app can restore.
        var dumpedRow = 120 << 20
    }

    private struct Replacement: Sendable {
        let link: MySQLLink
        /// For what is left to prepare.
        let deadline: ContinuousClock.Instant
        /// Why the server did not let the new connection start in the database that was in use.
        var refusal: DBError?
    }

    /// Logs in and prepares the session. `endpoint` differs from the address in `config` when a tunnel is open.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                               connectTimeout: Duration) async throws -> MySQLSession {
        try await connect(config: config, purpose: purpose, endpoint: endpoint, tlsServerName: tlsServerName, connectTimeout: connectTimeout, tuning: Tuning())
    }

    static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                        connectTimeout: Duration, tuning: Tuning, logins: CloudLogins = .shared) async throws -> MySQLSession {
        let database = config.database.flatMap { $0.isEmpty ? nil : $0 }
        guard database?.utf8.contains(0) != true else { throw DBError.unsupported("The database name contains a zero byte.") }
        let settings = try LinkSettings(config: config, endpoint: endpoint, tlsServerName: tlsServerName, isInteractive: purpose.isInteractive,
                                        connectTimeout: connectTimeout, logins: logins)
        let credentials = try await settings.credentials()
        let deadline = ContinuousClock.now + settings.connectTimeout
        let link: MySQLLink
        do {
            link = try await MySQLLink.connect(settings, as: credentials, database: database, timeout: settings.connectTimeout)
        } catch let error as UnavailableDatabase {
            throw error.reason
        }
        let session = MySQLSession(purpose: purpose, settings: settings, tuning: tuning, link: link, database: database)
        try await session.prepare(until: deadline)
        return session
    }

    private init(purpose: SessionPurpose, settings: LinkSettings, tuning: Tuning, link: MySQLLink, database: String?) {
        self.purpose = purpose
        self.settings = settings
        self.tuning = tuning
        self.link = link
        currentDatabase = database
        connectionID = UInt64(link.greeting.connectionID)
        serverInfo = ServerProduct.info(version: link.greeting.serverVersion, comment: "")
    }

    // MARK: State

    public var isAlive: Bool { !isClosed && link.isOpen }

    /// D14
    public var readOnlyGuarantee: ReadOnlyGuarantee {
        guard purpose.isReadOnly else { return .unchecked }
        return confirmsReadOnly ? .server(reason: "\(serverInfo.product) runs each statement in a read-only transaction, and confirms it every time.")
            : .nothingRuns(reason: "\(lackOfProof), so nothing can run in a session that only reads.")
    }

    /// Why a read-only session runs nothing here (RO-3). Vitess marks the transaction as read-only and never says that it is: its answers only have the
    /// flags of a transaction and of autocommit.
    var lackOfProof: String {
        ServerProduct.isVitess(serverInfo) ? "PlanetScale for MySQL, and any other Vitess, does not say whether a transaction is read-only"
            : "The server does not confirm that its transactions are read-only"
    }

    public func ping() async throws {
        try await exclusively {
            guard isAlive else { throw Self.lost }
            do { try await pingLink(within: .seconds(10)) } catch let error as LostAfterSending { throw error.reason }
        }
    }

    /// In its own task: a cancelled ping would leave its answer unread.
    private func pingLink(within limit: Duration) async throws {
        try await Task { [link] in
            try await withTimeout(limit, "The server did not answer in time.") { try await link.ping() }
        }.value
    }

    public func cancel() {
        guard calls.isBusy else { return }
        isCancelRequested = true
        running?.request(.cancelled)
        reconnection?.cancel()
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        guard calls.isBusy else { return await link.quit() }
        if running != nil {
            // The server notices a closed connection only when it writes to it.
            let killer = Killer(connectionID: connectionID, settings: settings)
            Task { if let connection = await killer.connect() { _ = await killer.order(on: connection) } }
        }
        link.close()
    }

    static let lost = DBError.connection("The connection to the server was lost.")
    private static let closed = DBError.connection("The session is closed.")

    /// Runs `body` when the calls before it end.
    func exclusively<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        try await calls.enter()
        isCancelRequested = false
        defer { calls.leave() }
        return try await body()
    }

    // MARK: Preparing

    /// On failure the link is closed.
    private func prepare(until deadline: ContinuousClock.Instant) async throws {
        let link = link, endpoint = settings.endpoint
        do {
            try await withTimeout(ContinuousClock.now.duration(to: deadline), "\(endpoint) did not finish preparing the session in time.") {
                try await withTaskCancellationHandler { try await self.configureSession() } onCancel: { link.close() }
            }
        } catch {
            link.close()
            throw Task.isCancelled ? DBError.cancelled : error
        }
    }

    /// Leaves the session as the rest of the driver expects it: utf8mb4, a mode that the lexer understands and, for read-only
    /// sessions, no writes (RO-3, RO-4).
    private func configureSession() async throws {
        try await configure("SET NAMES utf8mb4")
        try await turnOnAutocommit(announcing: !purpose.isReadOnly)
        messageLimit = nil
        // Not essential: a proxy may not answer them.
        if let row = try? await rows("SELECT CONNECTION_ID(), @@version_comment, @@max_allowed_packet").first, row.count == 3 {
            messageLimit = row[2].text.flatMap { Int($0) }.flatMap { $0 >= Self.smallestMessageLimit ? $0 : nil }
            serverInfo = ServerProduct.info(version: link.greeting.serverVersion, comment: row[1].text ?? "")
            // The handshake has room for 32 bits and TiDB uses 64. A proxy answers with the number of another connection.
            if let id = row[0].text.flatMap({ UInt64($0) }), UInt32(truncatingIfNeeded: id) == link.greeting.connectionID { connectionID = id }
        }
        hasTimeLimit = true
        currentTimeLimit = nil
        guard purpose.isReadOnly else { return try await refreshState(announcing: true) }

        let mode = try await rows("SELECT @@sql_mode").first?.first?.text ?? ""
        try await configure("SET SESSION sql_mode = \(try SQLDialect.mysql.textLiteral(SQLMode.readOnly(server: mode)))")
        do {
            try await configure("SET SESSION TRANSACTION READ ONLY")
        } catch DBError.server(let error) {
            throw DBError.unsupported("The server does not offer read-only sessions, so nothing can run: \(error.message)")
        }
        try await refreshState(announcing: false)
        confirmsReadOnly = try await confirmReadOnly()
    }

    /// Some compatible servers take the words and then allow writes. A server that does not even take them runs nothing later, and says why then.
    private func confirmReadOnly() async throws -> Bool {
        do { try await configure("START TRANSACTION READ ONLY") } catch DBError.server { return false }
        let status = await link.status
        try await configure("ROLLBACK")
        return status.isSuperset(of: [.inTransaction, .inReadOnlyTransaction])
    }

    private func configure(_ sql: String) async throws { _ = try await send(sql, .protected) }

    /// Without it, the first query of the driver itself opens a transaction that nobody ends: the grid would show the same old
    /// data for ever and could not save.
    private func turnOnAutocommit(announcing: Bool) async throws {
        let wasOn = await link.status.contains(.autocommit)
        do { try await configure("SET SESSION autocommit = 1") } catch DBError.server { return }
        if announcing, !wasOn, await link.status.contains(.autocommit) {
            pendingNotices.append("Autocommit is off by default in this server and on in this session: changes outside a transaction are saved at once.")
        }
    }

    /// Reads the database in use and the settings that a statement may have changed, and puts back the ones that the driver needs.
    func refreshState(announcing: Bool) async throws {
        let row: ResultRow?
        do {
            let sql = "SELECT DATABASE(), @@sql_mode, @@character_set_client, @@character_set_connection, @@character_set_results"
            row = try await send(sql, .protected).first?.rows.first
        } catch DBError.server where !purpose.isReadOnly {
            return // A proxy without these variables. The defaults of every server suit the driver.
        }
        guard let row, row.count == 5 else { throw WireReader.malformed }
        if row[0].text != currentDatabase { columnCache = [:] }
        currentDatabase = row[0].text
        let mode = row[1].text ?? ""
        if !SQLMode.isCompatible(mode) {
            guard !purpose.isReadOnly else { throw DBError.unsupported("The server does not let the session choose its sql_mode, so read-only sessions are not safe.") }
            try await configure("SET SESSION sql_mode = \(try SQLDialect.mysql.textLiteral(SQLMode.compatible(mode)))")
            if announcing { pendingNotices.append("ANSI_QUOTES and NO_BACKSLASH_ESCAPES are off in this session: \(AppIdentity.appName) needs the standard quotes of MySQL.") }
        }
        if !row[2...].allSatisfy({ $0.text == "utf8mb4" }) {
            try await configure("SET NAMES utf8mb4")
            if announcing { pendingNotices.append("This session always uses utf8mb4.") }
        }
    }

    func takeNotices() -> [String] {
        defer { pendingNotices = [] }
        return pendingNotices
    }

    /// Asks a connection that was idle for a while whether it still works, and closes it when it does not. A statement sent to a dead
    /// connection would wait for minutes, and nobody could tell whether it ran.
    private func probeIdleLink() async throws {
        guard link.isOpen else { return }
        if let lastUse = await link.lastUse, .now - lastUse < tuning.idleLimit { return }
        do { try await pingLink(within: tuning.probeLimit) } catch DBError.server { /* It answered. */ } catch { link.close() }
        try checkCancellation()
    }

    /// Reconnects an interactive session that dropped while idle (ENG-4). Nothing was sent yet, so nothing runs twice.
    func ensureConnected() async throws {
        guard !isClosed else { throw Self.closed }
        try await probeIdleLink()
        guard !isClosed else { throw Self.closed }
        guard !link.isOpen else { return }
        guard purpose.isInteractive else { throw Self.lost }
        let lostTransaction = hasOpenTransaction
        let attempt = Task { [settings, currentDatabase] in
            let credentials = try await settings.credentials()
            let deadline = ContinuousClock.now + settings.connectTimeout
            do {
                return Replacement(link: try await MySQLLink.connect(settings, as: credentials, database: currentDatabase, timeout: settings.connectTimeout), deadline: deadline)
            } catch let error as UnavailableDatabase {
                // Someone dropped or renamed it meanwhile. Insisting would leave no way to choose another one.
                let rest = ContinuousClock.now.duration(to: deadline)
                return Replacement(link: try await MySQLLink.connect(settings, as: credentials, database: nil, timeout: rest), deadline: deadline, refusal: error.reason)
            }
        }
        reconnection = attempt
        defer { reconnection = nil }
        let replacement = try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
        guard !isClosed else { replacement.link.close(); throw Self.closed }
        link = replacement.link
        hasOpenTransaction = false
        connectionID = UInt64(link.greeting.connectionID)
        columnCache = [:]
        pendingNotices = []
        if let refusal = replacement.refusal, let name = currentDatabase {
            pendingNotices.append("The database “\(name)” is not available any more, so none is selected. \(refusal.localizedDescription)")
            currentDatabase = nil
        }
        try await prepare(until: replacement.deadline)
        if lostTransaction {
            throw DBError.connection("The connection was lost and the server rolled back the open transaction. The session is connected again.")
        }
        pendingNotices.append("Connected again. Temporary tables and session variables were lost.")
    }

    /// Takes away everything that the last call left in the connection: a transaction, locks, variables, temporary tables. It also works
    /// after a cancellation. A server that cannot do it loses the connection.
    func startOver() async {
        guard isAlive else { return }
        isCancelRequested = false
        hasOpenTransaction = false
        columnCache = [:]
        // In its own task, because the one of the caller may be cancelled.
        await Task {
            do {
                try await withTimeout(Self.protectedTimeout, "The server did not reset the session in time.") { [link] in try await link.reset() }
                try await prepare(until: .now + settings.connectTimeout)
                pendingNotices = []
            } catch {
                link.close()
            }
        }.value
    }

    // MARK: Sending

    /// Of the last answer without an error.
    var serverStatus: ServerStatus { get async { await link.status } }

    enum StatementRole {
        /// Written by the user, or made of what the user typed.
        case user(isRead: Bool)
        /// A query of the driver itself, without effects.
        case introspection
        /// Prepares or ends something, or asks for the state of the session. Always runs to its end, even after `cancel`.
        case protected
    }

    /// Long enough for statements that only touch the session. Not for `COMMIT`.
    private static let protectedTimeout = Duration.seconds(30)

    func checkCancellation() throws {
        if isCancelRequested || Task.isCancelled { throw DBError.cancelled }
    }

    /// The least that `max_allowed_packet` can be. Less than this is not a limit.
    private static let smallestMessageLimit = 1024

    /// Refuses a statement that is too large for the server, which would hang up without reading it. Its explanation can get lost
    /// on the way, and then nobody could tell whether the statement ran.
    func checkSize(of sql: String, named name: String = "The statement") throws { try Self.checkSize(sql.utf8.count, limit: messageLimit, named: name) }

    static func checkSize(_ byteCount: Int, limit: Int?, named name: String) throws {
        let size = byteCount + 1 // and the code of the command
        guard let limit, size > limit else { return }
        // Exact numbers, because both can be almost the same.
        let style = IntegerFormatStyle<Int>.number.locale(Locale(identifier: "en_US"))
        throw DBError.unsupported("\(name) takes \(size.formatted(style)) bytes and the server accepts \(limit.formatted(style)) at most (max_allowed_packet).")
    }

    /// Sends one statement and waits for its whole answer, or for the server to stop it.
    func send(_ sql: String, _ role: StatementRole, rowLimit: Int? = nil, timeout: Duration? = nil) async throws -> [StatementResult] {
        try await send(Data(sql.utf8), role, rowLimit: rowLimit, timeout: timeout)
    }

    /// The same for a statement in the character set of the session, whichever it is.
    func send(_ statement: Data, _ role: StatementRole, rowLimit: Int? = nil, timeout: Duration? = nil) async throws -> [StatementResult] {
        var limits = tuning.limits
        limits.rows = rowLimit
        return try await exchange(of: statement.count, role, timeout: timeout) { [limits] link, isRead, interruption in
            try await link.query(statement, isRead: isRead, limits: limits, onLimit: { interruption.request(.rowLimit) })
        }
    }

    /// Gives the rows of a query of the driver to `sink` as they come, however many there are. When `sink` throws, the server is told
    /// to stop, and the session can go on.
    func stream(_ query: String, rowLimit: Int, into sink: some RowSink) async throws {
        try await exchange(of: query.utf8.count, .introspection, timeout: nil) { link, _, interruption in
            try await link.stream(query, rowLimit: rowLimit, into: sink, onFailure: { interruption.request(.rowLimit) })
        }
    }

    private func exchange<Answer: Sendable>(
        of byteCount: Int, _ role: StatementRole, timeout: Duration?,
        _ body: @escaping @Sendable (MySQLLink, _ isRead: Bool, Interruption) async throws -> Answer
    ) async throws -> Answer {
        let isProtected = if case .protected = role { true } else { false }
        let isRead = switch role {
        case .user(let isRead): isRead
        case .introspection: true
        case .protected: false
        }
        if !isProtected { try checkCancellation() }
        guard link.isOpen else { throw Self.lost }
        try Self.checkSize(byteCount, limit: messageLimit, named: "The statement")

        // Clocks overflow with the largest durations.
        let timeout = (timeout ?? (isProtected ? Self.protectedTimeout : nil)).map { min($0, .seconds(31_536_000)) }
        let link = link
        let interruption = Interruption(of: link, by: Killer(connectionID: connectionID, settings: settings), isRead: isRead, pace: tuning.pace)
        running = isProtected ? nil : interruption
        // In its own task: after a cancellation, the answer still has to be read.
        let work = Task { try await body(link, isRead, interruption) }
        let clock = timeout.map { timeout in
            Task {
                try await Task.sleep(for: timeout)
                interruption.request(.timeout)
            }
        }
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { if !isProtected { interruption.request(.cancelled) } }
        clock?.cancel()
        let (reason, mayLinger) = await interruption.finish()
        running = nil
        // MariaDB remembers a `KILL QUERY` that arrives late and stops the next statement with it: let it be this one.
        if mayLinger, link.isOpen { _ = try? await Task { try await withTimeout(.seconds(10), "") { try await link.query("DO 0") } }.value }
        return try Self.explain(outcome, reason: reason, isRead: isRead, role: role, timeout: timeout)
    }

    private static func explain<Answer>(_ outcome: Result<Answer, any Error>, reason: Interruption.Reason?, isRead: Bool, role: StatementRole,
                                        timeout: Duration?) throws -> Answer {
        let stopped: DBError? = switch reason {
        case .cancelled: .cancelled
        case .timeout: .timeout("The statement took longer than \(Self.describe(timeout ?? .zero)) and was stopped.")
        case .rowLimit, nil: nil
        }
        switch outcome {
        case .success(let answer):
            // `SELECT SLEEP(9)` ends well when it is stopped. A write that ended well did its work, and saying otherwise would be wrong.
            if let stopped, isRead { throw stopped }
            return answer
        case .failure(DBError.server(let error)):
            let code = error.code ?? ""
            if let stopped, isRead || ServerErrorCode.queryInterrupted.contains(code) { throw stopped }
            if ServerErrorCode.timeLimit.contains(code) { throw stopped ?? .timeout(error.message) }
            throw DBError.server(error)
        case .failure(let error as LostAfterSending):
            if let stopped, isRead { throw stopped }
            guard case .user = role else { throw error.reason }
            throw DBError.outcomeUnknown("The connection was lost before the answer arrived, so the statement may have run or not. \(error.reason.localizedDescription)")
        case .failure(let error):
            throw error
        }
    }

    private static func describe(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.hours, .minutes, .seconds, .milliseconds], width: .wide).locale(Locale(identifier: "en_US")))
    }

    /// Remembers whether the user has a transaction open, to say so if the connection drops.
    func noteTransaction() async {
        if link.isOpen { hasOpenTransaction = await link.status.contains(.inTransaction) }
    }
}

extension SessionPurpose {
    var isInteractive: Bool { if case .interactive = self { true } else { false } }
}

extension DBValue {
    /// Text of a value that is known to be text, whatever character set the server labels it with.
    var text: String? {
        if case .bytes(let data) = self { String(decoding: data, as: UTF8.self) } else { displayText }
    }
}
