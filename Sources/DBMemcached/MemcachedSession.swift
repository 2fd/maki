import DBCore
import DBLanguage
import DBNet
import Foundation

/// A session over the text protocol. Memcached cannot cancel a command, so cancelling closes the connection (ENG-3).
/// The next operation opens a new one, always before sending anything (ENG-4).
public actor MemcachedSession: KeyValueSession {
    public nonisolated let engine = Engine.memcached
    public nonisolated let purpose: SessionPurpose

    public private(set) var serverInfo: ServerInfo
    public var currentDatabase: String? { nil }
    public var isAlive: Bool { !isClosed && (isRetired || stream.isOpen) }

    private struct Target: Sendable {
        var endpoint: HostPort
        var tls: TLSConfig
        var tlsServerName: String
        var timeout: Duration
    }
    private let target: Target
    private var stream: ByteStream
    private var isClosed = false
    /// A connection that was idle for this long may be dead without anyone noticing, as after the Mac sleeps or a VPN reconnects.
    var idleLimit = Duration.seconds(30)
    var probeLimit = Duration.seconds(5)
    private var lastReply = ContinuousClock.now
    /// The connection was closed on purpose while a reply was arriving. Unlike a lost one, any session may replace it.
    private var isRetired = false
    private let turnstile = Turnstile()
    private var cancelRunning: (@Sendable () -> Void)?

    // State of the key browser, in `MemcachedSession+Keys.swift`.
    var readVersions: [Data: UInt64] = [:]
    var keySnapshot: KeySnapshot?
    /// Seconds the server clock is ahead of the local one, once known.
    var clockOffset: Int64?

    var version: MemcachedVersion? { MemcachedVersion(serverInfo.version) }
    /// The longest silence accepted in the middle of a reply that can be long.
    var idleTimeout: Duration { target.timeout }

    // MARK: Connecting

    /// `endpoint` differs from the host of `config` when a tunnel is open; `tlsServerName` is always the original host.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                               connectTimeout: Duration) async throws -> Self {
        var target = Target(endpoint: endpoint, tls: config.tls, tlsServerName: tlsServerName, timeout: connectTimeout)
        let (stream, info) = try await dial(target)
        // `prefer` may need seconds to find out that a server has no TLS: later connections use what the first one did.
        if target.tls.mode == .prefer { target.tls.mode = stream.isEncrypted ? .require : .disable }
        return Self(purpose: purpose, target: target, stream: stream, serverInfo: info)
    }

    private init(purpose: SessionPurpose, target: Target, stream: ByteStream, serverInfo: ServerInfo) {
        self.purpose = purpose
        self.target = target
        self.stream = stream
        self.serverInfo = serverInfo
    }

    private static func dial(_ target: Target) async throws -> (ByteStream, ServerInfo) {
        let start = ContinuousClock.now
        let stream = try await ByteStream.connect(to: target.endpoint, tls: target.tls, tlsServerName: target.tlsServerName, timeout: target.timeout)
        do {
            let remaining = max(.zero, target.timeout - start.duration(to: .now))
            let info = try await withTimeout(remaining, "\(target.endpoint) accepted the connection but did not answer.") {
                try await stream.write(MemcachedCommand.version.wireData)
                return try await readVersion(ReplyReader(stream: stream))
            }
            return (stream, info)
        } catch {
            stream.close()
            throw error
        }
    }

    static func readVersion(_ reader: ReplyReader) async throws -> ServerInfo {
        let line: Bytes
        do {
            line = try await reader.line()
        } catch DBError.server(let error) where error.code == "ERROR" && error.hint != nil {
            // Some proxies do not have the command. The rest may still work.
            return ServerInfo(product: "Memcached", version: "unknown")
        } catch DBError.server(let error) {
            throw DBError.connection("The server refused the connection: \(error.message)")
        }
        guard line.starts(with: "VERSION ".utf8) else {
            throw DBError.protocolViolation("The server does not answer like Memcached.")
        }
        return ServerInfo(product: "Memcached", version: ServerReply.printable(line.dropFirst("VERSION ".utf8.count)))
    }

    /// The current connection, or a new one if it is gone.
    @discardableResult
    func openStream() async throws -> ByteStream {
        try await probeIdleStream()
        guard !isClosed else { throw Self.closedError }
        if stream.isOpen { return stream }
        guard isRetired || purpose.isInteractive else { throw DBError.connection("The connection with the server was lost.") }
        let (fresh, info) = try await Self.dial(target)
        guard !isClosed else {
            fresh.close()
            throw Self.closedError
        }
        stream = fresh
        lastReply = .now
        serverInfo = info
        isRetired = false
        clockOffset = nil
        return fresh
    }

    /// Asks a connection that was idle for a while whether it still works, and closes it when it does not. A command sent to a dead
    /// connection would wait for minutes, and nobody could tell whether it ran.
    private func probeIdleStream() async throws {
        guard !isClosed, stream.isOpen, .now - lastReply >= idleLimit else { return }
        do {
            _ = try await withTimeout(probeLimit, "The server did not answer.") { [stream] in
                try await stream.write(MemcachedCommand.version.wireData)
                return try await Self.readVersion(ReplyReader(stream: stream))
            }
            lastReply = .now
        } catch {
            stream.close()
        }
        guard !Task.isCancelled else { throw DBError.cancelled }
    }

    private static let closedError = DBError.connection("The session is closed.")

    // MARK: Running

    /// Runs `body` alone, in a task that `cancel()` can reach.
    func perform<Value: Sendable>(
        timeout: Duration? = nil, _ body: @escaping @Sendable (isolated MemcachedSession) async throws -> Value
    ) async throws -> Value {
        try await turnstile.enter()
        defer { turnstile.leave() }
        guard !isClosed else { throw Self.closedError }
        let task = Task {
            try await withTimeout(timeout, "The server did not answer in time. The last command may have run.") { try await body(self) }
        }
        cancelRunning = { task.cancel() }
        defer { cancelRunning = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Sends one request and reads its whole reply. Unless the reply was read to its end, the connection is closed: its next
    /// bytes would be taken as the reply to another command.
    func exchange<Value>(_ request: Data, read: (ReplyReader) async throws -> Value) async throws -> Value {
        let stream = try await openStream()
        do {
            try await stream.write(request)
            let value = try await read(ReplyReader(stream: stream))
            lastReply = .now
            return value
        } catch let error as DBError {
            switch error {
            case .server, .conflict, .unsupported:
                throw error
            case .connection(let reason), .tls(let reason):
                stream.close()
                throw DBError.outcomeUnknown("The connection was lost before the reply arrived, so the command may have run. \(reason)")
            default:
                stream.close()
                throw error
            }
        } catch {
            stream.close()
            throw error
        }
    }

    /// Closes the connection to skip the rest of a reply, or because the server may have lost track of what was sent.
    func retireConnection() {
        isRetired = true
        stream.close()
    }

    public func cancel() async { cancelRunning?() }

    public func close() async {
        isClosed = true
        cancelRunning?()
        stream.close()
        keySnapshot = nil
        readVersions = [:]
    }

    public func ping() async throws {
        try await perform(timeout: target.timeout) { session in
            _ = try await session.exchange(MemcachedCommand.version.wireData) { try await Self.readVersion($0) }
        }
    }

    // MARK: Tables, which Memcached does not have

    public func listDatabases() async throws -> [String] { [] }
    public func useDatabase(_ name: String) async throws { throw DBError.unsupported("Memcached has a single database.") }
    public func listSchemas() async throws -> [String] { [] }
    public func listObjects(schema: String?) async throws -> [ObjectInfo] { [] }
    public func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw Self.noTables }
    public func browse(_ request: BrowseRequest) async throws -> ResultSet { throw Self.noTables }
    public func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw Self.noTables }
    public func preview(_ changes: ChangeSet) async throws -> [String] { throw Self.noTables }
    public func apply(_ changes: ChangeSet) async throws { throw Self.noTables }

    private static let noTables = DBError.unsupported("Memcached stores keys, not tables.")
}

private extension SessionPurpose {
    var isInteractive: Bool { if case .interactive = self { true } else { false } }
}
