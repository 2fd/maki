import DBCore
import DBNet
import Foundation

/// Everything needed to log in, as many times as needed.
struct LinkSettings: Sendable {
    let endpoint: HostPort
    let tls: TLSConfig
    let tlsServerName: String
    let credentials: Credentials
    let isInteractive: Bool
}

/// What a statement returned: rows, or a completion without them.
struct StatementResult: Sendable {
    var columns: [ResultColumn] = []
    var rows: [ResultRow] = []
    var affectedRows: UInt64?
    var info: String?
    var warningCount = 0
    var truncation: Truncation?

    enum Truncation: Sendable { case rowLimit, byteLimit }
}

struct ResultLimits: Sendable {
    var rows: Int?
    /// Bytes for one result set, as received plus what each value takes in memory.
    var bytes = 512 << 20
    /// Bytes of one row.
    var row = 64 << 20
}

/// Takes the rows of a query as they come. It runs inside the connection: nothing more is read until it returns, so the server waits
/// for whoever is slower.
protocol RowSink: Sendable {
    func begin(_ columns: [ColumnType]) throws
    /// One row as the server sent it: the text of each value after its length.
    func add(_ row: Data) throws
}

/// A row of a stream that is larger than the limit.
struct OversizedRow: Error {
    let byteCount: Int
    let limit: Int
}

/// The connection was lost after a statement went out: the server may or may not have run it.
struct LostAfterSending: Error { let reason: DBError }

/// One logged-in connection. Runs one command at a time; the session takes care of that.
///
/// Errors that leave the conversation out of step close the connection, so that a late answer is never taken for the answer
/// to the next command.
actor MySQLLink {
    nonisolated let greeting: Greeting
    /// From the last successful response.
    private(set) var status: ServerStatus
    /// When the last command ended. `nil` when its answer may be the last one of this connection.
    private(set) var lastUse: ContinuousClock.Instant? = .now
    private nonisolated let stream: ByteStream
    private let channel: PacketChannel
    private let capabilities: Capabilities

    private enum Command { static let quit: UInt8 = 0x01, query: UInt8 = 0x03, ping: UInt8 = 0x0E, reset: UInt8 = 0x1F }
    private static let maximumColumns = 16_384
    private static let maximumMetadataBytes = 16 << 20
    private static let maximumResults = 1000

    private init(greeting: Greeting, status: ServerStatus, channel: sending PacketChannel, capabilities: Capabilities) {
        self.greeting = greeting
        self.status = status
        self.channel = channel
        self.capabilities = capabilities
        stream = channel.stream
    }

    nonisolated var isOpen: Bool { stream.isOpen }
    nonisolated func close() { stream.close() }

    // MARK: Connecting

    /// Throws `UnavailableDatabase` when only `database` is in the way.
    static func connect(_ settings: LinkSettings, database: String?, timeout: Duration) async throws -> MySQLLink {
        let deadline = ContinuousClock.now + timeout
        let prelude = MySQLStartTLS(hasDatabase: database != nil, isInteractive: settings.isInteractive)
        let stream = try await ByteStream.connect(to: settings.endpoint, tls: settings.tls, tlsServerName: settings.tlsServerName,
                                                  prelude: prelude, timeout: timeout)
        do {
            return try await withTimeout(ContinuousClock.now.duration(to: deadline), "\(settings.endpoint) did not finish the login in time.") {
                try await logIn(stream, settings, database: database)
            }
        } catch {
            stream.close()
            throw error
        }
    }

    private static func logIn(_ stream: ByteStream, _ settings: LinkSettings, database: String?) async throws -> MySQLLink {
        let greeting: Greeting
        let channel: PacketChannel
        if let captured = stream.preludeData {
            greeting = try Greeting(captured)
            channel = PacketChannel(stream: stream, nextSequence: 2) // after the greeting and the request for TLS
        } else {
            channel = PacketChannel(stream: stream)
            let payload = try await channel.receiveSmall()
            if let refusal = Greeting.refusal(payload) { throw DBError.connection(refusal) }
            greeting = try Greeting(payload)
        }
        let capabilities = Capabilities.negotiated(offered: greeting.capabilities, hasDatabase: database != nil,
                                                   isInteractive: settings.isInteractive, usesTLS: stream.isEncrypted)
        let login = LoginExchange(greeting: greeting, credentials: settings.credentials, database: database, capabilities: capabilities,
                                  isEncrypted: stream.isEncrypted)
        let completion = try await login.run(on: channel)
        return MySQLLink(greeting: greeting, status: completion.status, channel: channel, capabilities: capabilities)
    }

    // MARK: Commands

    func ping() async throws { try await command(Command.ping, readAnswer: readCompletion) }

    /// Rolls back, releases locks, and forgets variables and temporary tables, as if the connection had just logged in.
    func reset() async throws { try await command(Command.reset, readAnswer: readCompletion) }

    private func readCompletion() async throws {
        let packet = try await channel.receiveSmall()
        if packet.first == ErrorPacket.header { throw DBError.server(try ErrorPacket(packet).serverError) }
        status = try CompletionPacket(ok: packet).status
    }

    /// Runs one statement and reads everything that the server answers.
    ///
    /// Past a limit, the rest is read and thrown away. For a read, `onLimit` is then called to stop the server, and how the
    /// statement ends does not matter any more.
    func query(_ statement: Data, isRead: Bool = false, limits: ResultLimits = ResultLimits(),
               onLimit: @escaping @Sendable () -> Void = {}) async throws -> [StatementResult] {
        try await command(Command.query, statement) {
            try await self.readResults(isRead: isRead, limits: limits, onLimit: onLimit)
        }
    }

    func query(_ sql: String) async throws -> [StatementResult] { try await query(Data(sql.utf8)) }

    /// Hands the rows of a query without effects to `sink`, one at a time.
    ///
    /// When it throws, or a row is larger than `rowLimit`, `onFailure` is called to stop the server, the rows that still arrive are
    /// thrown away and the error comes out once the answer ended: the connection stays in step.
    func stream(_ query: String, rowLimit: Int, into sink: some RowSink, onFailure: @escaping @Sendable () -> Void) async throws {
        let failure = try await command(Command.query, Data(query.utf8)) {
            try await self.readStream(rowLimit: rowLimit, into: sink, onFailure: onFailure)
        }
        if let failure { throw failure }
    }

    /// Says goodbye, so that the server does not count an aborted connection.
    func quit() async {
        channel.beginCommand()
        try? await channel.send(Data([Command.quit]))
        close()
    }

    private func command<Value: Sendable>(_ code: UInt8, _ argument: Data = Data(), readAnswer: () async throws -> Value) async throws -> Value {
        guard isOpen else { throw DBError.connection("The connection to the server was lost.") }
        channel.beginCommand()
        do {
            do {
                try await channel.send([code] + argument)
            } catch {
                // A server that refuses a message for its size says so and hangs up without reading the rest: nothing ran.
                guard let refusal = await channel.receiveRefusal() else { throw error }
                close()
                throw DBError.server(refusal)
            }
            let answer = try await readAnswer()
            lastUse = .now
            return answer
        } catch let error as DBError {
            switch error {
            case .server(let reason):
                // MySQL hangs up after it refuses a message. MariaDB may go on.
                lastUse = reason.code == ServerErrorCode.messageTooLarge ? nil : .now
                throw error
            case .unsupported:
                lastUse = .now
                throw error
            case .protocolViolation:
                close()
                throw error
            default:
                close()
                throw LostAfterSending(reason: error)
            }
        }
    }

    // MARK: Results

    private func readResults(isRead: Bool, limits: ResultLimits, onLimit: @Sendable () -> Void) async throws -> [StatementResult] {
        var results: [StatementResult] = []
        var oversizedRow: Int?
        repeat {
            let head = try await channel.receiveSmall()
            var result = StatementResult()
            switch head.first {
            case 0x00:
                let completion = try CompletionPacket(ok: head)
                status = completion.status
                result.affectedRows = completion.affectedRows
                result.info = completion.info
                result.warningCount = completion.warningCount
                // A procedure ends with its own completion, which says nothing after its result sets.
                if let last = results.indices.last, !results[last].columns.isEmpty {
                    results[last].warningCount = completion.warningCount
                    continue
                }
            case ErrorPacket.header:
                throw DBError.server(try ErrorPacket(head).serverError)
            case 0xFB:
                throw DBError.protocolViolation("The server asked for a file of this Mac. \(AppIdentity.appName) never sends files.")
            default:
                var reader = WireReader(head)
                let types = try await readColumns(count: try reader.lengthEncodedInteger())
                result.columns = types.map(\.resultColumn)
                try await readRows(types, into: &result, oversizedRow: &oversizedRow, isRead: isRead, limits: limits, onLimit: onLimit)
            }
            if results.count < Self.maximumResults { results.append(result) }
        } while status.contains(.moreResults)
        if let oversizedRow {
            throw DBError.unsupported("A row takes \(oversizedRow >> 20) MB and the limit is \(limits.row >> 20) MB. Choose fewer columns.")
        }
        return results
    }

    private func readColumns(count: UInt64) async throws -> [ColumnType] {
        guard count > 0, count <= UInt64(Self.maximumColumns) else { throw WireReader.malformed }
        var types: [ColumnType] = []
        var byteCount = 0
        for _ in 0..<count {
            let packet = try await channel.receiveSmall()
            byteCount += packet.count
            guard byteCount <= Self.maximumMetadataBytes else { throw DBError.protocolViolation("The server sent too much data about the columns.") }
            types.append(ColumnType(try ColumnDefinition(packet)))
        }
        if !capabilities.contains(.deprecateEOF) {
            guard try await channel.receiveSmall().first == 0xFE else { throw WireReader.malformed }
        }
        return types
    }

    private func readRows(_ types: [ColumnType], into result: inout StatementResult, oversizedRow: inout Int?, isRead: Bool,
                          limits: ResultLimits, onLimit: @Sendable () -> Void) async throws {
        var byteCount = 0
        let end = try await forEachRow(limit: limits.row, isRead: isRead, onStop: onLimit) { received in
            guard case .packet(let packet) = received else {
                if case .oversized(let size) = received { oversizedRow = size }
                return false
            }
            byteCount += packet.count + types.count * MemoryLayout<DBValue>.stride
            if let limit = limits.rows, result.rows.count >= limit {
                result.truncation = .rowLimit
            } else if byteCount > limits.bytes {
                result.truncation = .byteLimit
            } else {
                result.rows.append(try Self.decodeRow(packet, types))
                return true
            }
            return false
        }
        if let end { result.warningCount = end.warningCount }
    }

    private func readStream(rowLimit: Int, into sink: some RowSink, onFailure: @Sendable () -> Void) async throws -> (any Error)? {
        let head = try await channel.receiveSmall()
        switch head.first {
        case ErrorPacket.header: throw DBError.server(try ErrorPacket(head).serverError)
        case 0x00, 0xFB: throw DBError.protocolViolation("The server did not answer a query with rows.")
        default: break
        }
        var reader = WireReader(head)
        let types = try await readColumns(count: try reader.lengthEncodedInteger())
        var failure: (any Error)?
        do { try sink.begin(types) } catch { failure = error; onFailure() }
        _ = try await forEachRow(limit: rowLimit, isRead: true, isWanted: failure == nil, onStop: onFailure) { received in
            do {
                switch received {
                case .packet(let packet): try sink.add(packet)
                case .oversized(let size): throw OversizedRow(byteCount: size, limit: rowLimit)
                }
                return true
            } catch {
                failure = error
                return false
            }
        }
        guard !status.contains(.moreResults) else { throw DBError.protocolViolation("The server sent more results than one query has.") }
        return failure
    }

    /// Reads the rows of a result to their end. Once `take` returns false, the rest are read and thrown away. For a read, `onStop` is
    /// then called to stop the server, how the statement ends does not matter any more, and there may be no completion to return.
    private func forEachRow(limit: Int, isRead: Bool, isWanted: Bool = true, onStop: @Sendable () -> Void,
                            _ take: (PacketChannel.Received) throws -> Bool) async throws -> CompletionPacket? {
        var isWanted = isWanted
        do {
            while true {
                let received = try await channel.receive(limit: limit)
                if case .packet(let packet) = received {
                    if packet.first == ErrorPacket.header { throw DBError.server(try ErrorPacket(packet).serverError) }
                    if let end = try CompletionPacket(endOfRows: packet, capabilities: capabilities) {
                        status = end.status
                        return end
                    }
                }
                guard isWanted else { continue }
                isWanted = try take(received)
                if !isWanted, isRead { onStop() }
            }
        } catch let error as DBError where !isWanted && isRead {
            // The rows asked for are here. Usually this is the server reporting that it was told to stop.
            if case .server = error {} else { close() }
            status.remove(.moreResults)
            return nil
        }
    }

    private static func decodeRow(_ packet: Data, _ types: [ColumnType]) throws -> ResultRow {
        var reader = WireReader(packet)
        var row = ResultRow()
        row.reserveCapacity(types.count)
        for type in types { row.append(try reader.rowField().map(type.value) ?? .null) }
        guard reader.isAtEnd else { throw WireReader.malformed }
        return row
    }
}
