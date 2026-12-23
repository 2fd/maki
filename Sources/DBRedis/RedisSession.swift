import DBCore
import DBLanguage
import DBNet
import Foundation

/// A session with Redis, or with a server that speaks its protocol: Valkey, KeyDB, Dragonfly, Upstash.
///
/// Redis has no way to stop one command, so cancelling closes the connection (ENG-3). The next call opens another one, on
/// the same database.
public actor RedisSession: KeyValueSession {
    public nonisolated let engine = Engine.redis
    public nonisolated let purpose: SessionPurpose
    public private(set) var serverInfo: ServerInfo
    public var currentDatabase: String? { String(database) }
    public var isAlive: Bool { ended == nil && link.isOpen }

    /// For the calls that have no timeout of their own.
    private static let internalTimeout = Duration.seconds(30)

    /// A connection that was idle for this long may be dead without anyone noticing, as after the Mac sleeps or a VPN reconnects.
    var idleLimit = Duration.seconds(30)
    var probeLimit = Duration.seconds(5)
    private var lastReply = ContinuousClock.now
    /// How long the server may stay silent in the middle of a dump or a restore, which have no timeout (CLI-7). One big key can take a while.
    var stallLimit = Duration.seconds(120)
    /// Pages of a scan in a row without anything new before a dump gives up. A table that lost most of its keys has many of them.
    var maximumIdlePages = 100_000

    private let connector: RedisConnector
    private let calls = CallQueue()
    private var link: RedisLink
    private var commandFlags: ServerCommandFlags?
    private(set) var isCluster: Bool
    private(set) var database: Int
    private var transaction = Transaction()
    /// Set when the session is over and must not reconnect.
    private var ended: DBError?

    /// What a dropped connection takes with it.
    private struct Transaction {
        /// After `MULTI`: the server queues commands instead of running them.
        var isQueuing = false
        /// After `WATCH`.
        var isWatching = false
    }

    // MARK: Connection

    /// - Parameters:
    ///   - endpoint: Where to connect. It differs from the host in `config` when a tunnel is open.
    ///   - tlsServerName: The name that the certificate must have.
    ///   - connectTimeout: For the whole operation, until the session is logged in. Also for later reconnections.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                               connectTimeout: Duration) async throws -> RedisSession {
        let name = config.database.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        let connector = RedisConnector(config: config, endpoint: endpoint, tlsServerName: tlsServerName, timeout: connectTimeout,
                                       isReadOnly: purpose.isReadOnly)
        let database = try number(ofDatabase: name)
        return RedisSession(connector: connector, purpose: purpose, database: database, opened: try await connector.open(database: database))
    }

    private init(connector: RedisConnector, purpose: SessionPurpose, database: Int, opened: RedisConnector.Opened) {
        self.connector = connector
        self.purpose = purpose
        self.database = database
        link = opened.link
        serverInfo = opened.serverInfo
        isCluster = opened.isCluster
        commandFlags = opened.commandFlags
    }

    public func cancel() async { calls.cancelAll() }

    public func close() async {
        ended = ended ?? .connection("The connection is closed.")
        calls.cancelAll()
        link.close()
    }

    public func ping() async throws {
        try await perform { session in try await session.sendPing() }
    }

    private func sendPing() async throws {
        try await connectIfNeeded()
        // Inside MULTI it would become part of the transaction.
        guard !transaction.isQueuing else { return }
        _ = try await exchange([request("PING")], mayWrite: false)
    }

    // MARK: Commands

    public func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let commands = try RedisCommandParser.parse(text)
        guard commands.count <= 1 || !purpose.isReadOnly else {
            throw DBError.unsupported("A read-only session runs one command at a time.")
        }
        // Checked before the first one runs, so that a refusal never leaves the text half done.
        for command in commands { try check(command) }
        return try await perform(timeout: options.timeout) { session in
            var results: [ResultSet] = []
            for command in commands {
                results.append(try await session.run(command, rowLimit: options.rowLimit, position: commands.count > 1 ? command.range.lowerBound : nil))
            }
            return results
        }
    }

    private func check(_ command: RedisCommand) throws {
        if purpose.isReadOnly, let refusal = CommandGuard.readOnlyRefusal(of: command, server: commandFlags) { throw DBError.unsupported(refusal) }
        if let refusal = CommandGuard.takeover(by: command) { throw DBError.unsupported(refusal) }
    }

    private func run(_ command: RedisCommand, rowLimit: Int?, position: Int?) async throws -> ResultSet {
        try await connectIfNeeded()
        // Again, because a new connection may have brought other flags.
        try check(command)
        if command.name == "SELECT", transaction.isQueuing {
            throw DBError.unsupported("SELECT cannot run inside a transaction here. Run it before MULTI.")
        }
        let shape = ReplyShape(command)
        let start = ContinuousClock.now
        if command.name == "EXEC" { transaction = Transaction() }
        let reply = try await exchange([command.arguments], rowLimit: shape.hasRowsOutside ? rowLimit : nil, itemsPerRow: shape.itemsPerRow,
                                       mayWrite: true)[0]
        track(command, reply.value)
        var result = ReplyGrid(try reply.get(position: position), cut: reply.cut, shape: shape, rowLimit: rowLimit).result
        if command.name == "EXEC", reply.value == .null {
            result.notices.append("A watched key changed, so the transaction did not run.")
        }
        result.duration = start.duration(to: .now)
        return result
    }

    private func track(_ command: RedisCommand, _ reply: RESPValue) {
        switch (command.name, reply) {
        // The most reliable sign, whatever the command was.
        case (_, .status("QUEUED")): transaction.isQueuing = true
        case ("SELECT", .status("OK")): database = command.keyword(at: 1).flatMap { Int($0) } ?? database
        case ("MULTI", .status("OK")): transaction.isQueuing = true
        case ("WATCH", .status("OK")): transaction.isWatching = true
        case ("DISCARD", .status("OK")), ("UNWATCH", .status("OK")): transaction = Transaction()
        default: break
        }
    }

    // MARK: Databases

    public func listDatabases() async throws -> [String] {
        try await perform { session in try await session.databaseNumbers().map(String.init) }
    }

    /// Redis does not list its databases. All of them exist, with or without keys.
    private func databaseNumbers() async throws -> [Int] {
        let replies = try await read([request("INFO", "keyspace"), request("CONFIG", "GET", "databases")])
        let used = InfoReport(replies[0].text ?? "").databasesWithKeys
        var count = 16
        if isCluster {
            count = 1
        } else if let configured = replies[1].pairs?.first?.second.integer, (1...1024).contains(configured) {
            count = Int(configured)
        }
        return Set(0..<count).union(used).union([database]).sorted()
    }

    public func useDatabase(_ name: String) async throws {
        let number = try Self.number(ofDatabase: name)
        try await perform { session in try await session.select(number) }
    }

    private func select(_ number: Int) async throws {
        try await connectIfNeeded()
        try requireNoQueue()
        _ = try await exchange([request("SELECT", number)], mayWrite: false)[0].get()
        database = number
    }

    private static func number(ofDatabase name: String) throws -> Int {
        guard let number = Int(name), number >= 0 else { throw DBError.unsupported("Redis databases are numbers, such as 0.") }
        return number
    }

    // MARK: Not in Redis

    public func listSchemas() async throws -> [String] { [] }
    public func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    public func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw Self.noTables }
    public func browse(_ request: BrowseRequest) async throws -> ResultSet { throw Self.noTables }
    public func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw Self.noTables }
    public func preview(_ changes: ChangeSet) async throws -> [String] { throw Self.noTables }
    public func apply(_ changes: ChangeSet) async throws { throw Self.noTables }
    private static let noTables = DBError.unsupported("Redis has keys, not tables.")

    // MARK: Plumbing shared with the key browser

    /// Runs one call at a time. A timeout or a cancellation ends the connection if a reply was on its way.
    func perform<Value: Sendable>(timeout: Duration? = internalTimeout,
                                  _ operation: @escaping @Sendable (RedisSession) async throws -> Value) async throws -> Value {
        try await calls.run {
            try await withTimeout(timeout, "The server did not finish in time. The command may still have run.") { try await operation(self) }
        }
    }

    /// Sends commands that change nothing and returns their replies, errors included. A dropped connection is only that.
    func read(_ commands: [[Data]]) async throws -> [RESPValue] {
        try await readReplies(commands).map { $0.cut == .everything ? .error(Self.tooLarge) : $0.value }
    }

    /// The same, for calls that can ask for less when a reply does not fit in memory.
    func readReplies(_ commands: [[Data]]) async throws -> [RedisReply] {
        try await connectIfNeeded()
        try requireNoQueue()
        return try await exchange(commands, mayWrite: false)
    }

    /// Sends commands that may change data and returns their replies, errors included.
    func write(_ commands: [[Data]]) async throws -> [RESPValue] {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        try await connectIfNeeded()
        try requireNoQueue()
        return try await exchange(commands, mayWrite: true).map(\.value)
    }

    /// For calls that need a transaction of their own, which would end the one of the user.
    func requireNoWatch() throws {
        if transaction.isWatching { throw DBError.unsupported("Finish the open transaction first, with EXEC or UNWATCH.") }
    }

    private func requireNoQueue() throws {
        if transaction.isQueuing { throw DBError.unsupported("Finish the open transaction first, with EXEC or DISCARD.") }
    }

    private static let tooLarge = RedisError(Data("The value is too large to show.".utf8))

    /// Asks a connection that was idle for a while whether it still works, and closes it when it does not. A command sent to a dead
    /// connection would wait for minutes, and nobody could tell whether it ran.
    private func probeIdleLink() async throws {
        // After MULTI, the question would become part of the transaction.
        guard link.isOpen, !transaction.isQueuing, .now - lastReply >= idleLimit else { return }
        do {
            _ = try await withTimeout(probeLimit, "The server did not answer.") { [link] in
                try await link.send([request("PING")])
                return try await link.receive()
            }
            lastReply = .now
        } catch {
            link.close()
        }
        guard !Task.isCancelled else { throw DBError.cancelled }
    }

    /// Reconnects only here, before anything is sent, so nothing ever runs twice (ENG-4).
    private func connectIfNeeded() async throws {
        if let ended { throw ended }
        try await probeIdleLink()
        if let ended { throw ended }
        guard !link.isOpen else { return }
        if transaction.isQueuing || transaction.isWatching {
            transaction = Transaction()
            throw DBError.connection("The connection was lost and the open transaction with it. Nothing in it ran.")
        }
        let opened = try await connector.open(database: database)
        if let ended {
            opened.link.close()
            throw ended
        }
        link = opened.link
        lastReply = .now
        serverInfo = opened.serverInfo
        isCluster = opened.isCluster
        commandFlags = opened.commandFlags
    }

    private func exchange(_ commands: [[Data]], rowLimit: Int? = nil, itemsPerRow: Int = 1, mayWrite: Bool) async throws -> [RedisReply] {
        do {
            try await link.send(commands)
            var replies: [RedisReply] = []
            for _ in commands { replies.append(try await link.receive(rowLimit: rowLimit, itemsPerRow: itemsPerRow)) }
            lastReply = .now
            return replies
        } catch {
            abandonLink(after: error)
            switch error {
            case DBError.connection(let reason) where mayWrite, DBError.tls(let reason) where mayWrite:
                throw DBError.outcomeUnknown("\(reason) The command was already sent, so it may have run.")
            default: throw error
            }
        }
    }

    /// Whatever is still on its way would be taken for the reply to another command.
    private func abandonLink(after error: any Error) {
        link.close()
        if case DBError.protocolViolation = error {
            ended = ended ?? .connection("The connection was closed because the server sent something unexpected.")
        }
    }

    /// Runs work of many commands that sends and receives by itself. All of it goes through one connection: the cursor of a scan, and what
    /// the work found out about the server, may be wrong in another one.
    func onOneLink<Value: Sendable>(_ work: (RedisLink) async throws -> Value) async throws -> Value {
        try await connectIfNeeded()
        try requireNoQueue()
        try requireNoWatch()
        do {
            await link.setPatience(stallLimit)
            let value = try await work(link)
            await link.setPatience(nil)
            lastReply = .now
            return value
        } catch {
            abandonLink(after: error)
            throw error
        }
    }
}
