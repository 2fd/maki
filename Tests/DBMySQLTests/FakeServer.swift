import CryptoKit
import DBCore
import Foundation
import Network
// Keys and identities never change once made.
@preconcurrency import Security
import Synchronization

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Answer of the fake server to one statement.
enum FakeReply: Sendable {
    case ok(affected: UInt64 = 0, status: UInt16? = nil, warnings: UInt16 = 0, info: String = "")
    case rows([FakeColumn], [[FakeValue]], warnings: UInt16 = 0)
    /// Result sets of a procedure, and then its completion.
    case resultSets([([FakeColumn], [[FakeValue]])])
    case error(UInt16, String, state: String = "HY000")
    /// Writes its own packets.
    case custom(@Sendable (FakeConnection) async throws -> Void)
}

/// An in-process server on the loopback interface that logs in clients and answers the statements that a session depends on.
/// `respond` answers the rest, or changes the answer to any of them.
final class FakeServer: Sendable {
    /// What MySQL 8.4 offers: every flag except the ones that would change the format of the packets unasked.
    static let allCapabilities: UInt32 = 0xDFFF_FFFF

    enum Login: Sendable {
        case nativePassword
        case cachingSHA2(isCached: Bool)
        /// Greets with the first plugin and then switches to the one of the account.
        case switching(to: String)
        case refused(UInt16, String)
        case custom(@Sendable (FakeConnection, FakeLogin) async throws -> Void)
    }

    struct Options: Sendable {
        var version = "8.4.5"
        var comment = "MySQL Community Server - GPL"
        var capabilities = FakeServer.allCapabilities
        var plugin = "caching_sha2_password"
        var login = Login.cachingSHA2(isCached: true)
        var password = "secret"
        var identity: SecIdentity?
        var privateKey: SecKey?
        var publicKeyPEM = ""
        var sqlMode = "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION"
        /// MySQL sets `SERVER_STATUS_IN_TRANS_READONLY`; TiDB accepts the words and does not.
        var confirmsReadOnly = true
        var greetingError: [UInt8]?
        /// With `false`, a read opens a transaction that lasts until someone ends it.
        var autocommit = true
        /// Knows `COM_RESET_CONNECTION`.
        var resets = true
        /// What the server says that it accepts.
        var maxAllowedPacket = 64 << 20
        /// The length that it really refuses, with an error and without reading the message, as `mysqld` does.
        var refusedLength = Int.max
        /// Error after the password, by the database that the login names and the number of the connection.
        var databaseError: @Sendable (String?, UInt32) -> (UInt16, String)? = { _, _ in nil }
    }

    /// How `COM_RESET_CONNECTION` appears among the statements.
    static let reset = "(reset)"

    typealias Respond = @Sendable (String, FakeConnection) async throws -> FakeReply?

    let port: Int
    let options: Options
    private let listener: NWListener
    private let shared: Shared
    private let respond: Respond

    final class Shared: Sendable {
        struct State {
            var connections: [FakeConnection] = []
            var statements: [(connection: UInt32, sql: String)] = []
            /// The same ones as they arrived, which may not be text.
            var messages: [Data] = []
        }
        let state = Mutex(State())
    }

    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    var connections: [FakeConnection] { shared.state.withLock { $0.connections } }
    /// Statements in order of arrival, from every connection.
    var statements: [String] { shared.state.withLock { $0.statements.map(\.sql) } }
    var messages: [Data] { shared.state.withLock { $0.messages } }
    /// Without the ones that prepare a session.
    var userStatements: [String] { statements.filter { !Self.isPreparation($0) } }

    private static func isPreparation(_ sql: String) -> Bool {
        sql.hasPrefix("SET ") || sql.hasPrefix("SELECT CONNECTION_ID()") || sql.hasPrefix("SELECT DATABASE()") || sql == "SELECT @@sql_mode"
    }

    init(_ options: Options = Options(), respond: @escaping Respond = { _, _ in nil }) async throws {
        let queue = DispatchQueue(label: "FakeServer")
        let parameters = NWParameters(tls: nil)
        let greeting = Self.nonce()
        var protocols: [NWProtocolOptions] = []
        if let identity = options.identity.flatMap(sec_identity_create) {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
            let prelude = NWProtocolFramer.Options(definition: ServerStartTLS.definition)
            prelude["greeting"] = Data(FakeConnection.frame(Self.greeting(options, connectionID: 1, nonce: greeting), sequence: 0))
            protocols = [tls, prelude]
        }
        parameters.defaultProtocolStack.applicationProtocols = protocols
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let shared = Shared()
        listener.newConnectionHandler = { connection in
            let peer = shared.state.withLock { state in
                let peer = FakeConnection(connection, id: UInt32(state.connections.count + 1), nonce: options.identity == nil ? Self.nonce() : greeting)
                state.connections.append(peer)
                return peer
            }
            connection.start(queue: queue)
            Task {
                try? await Self.serve(peer, options, shared, respond)
                peer.close()
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener?.port?.rawValue ?? 0))
                case .failed(let error), .waiting(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        self.shared = shared
        self.options = options
        self.respond = respond
    }

    deinit {
        listener.cancel()
        connections.forEach { $0.reset() }
    }

    /// 20 random bytes without zeros, as servers make them.
    private static func nonce() -> [UInt8] { (0..<20).map { _ in UInt8.random(in: 1...127) } }

    private static func greeting(_ options: Options, connectionID: UInt32, nonce: [UInt8]) -> [UInt8] {
        let ssl: UInt32 = 1 << 11
        return FakeWire.greeting(version: options.version, connectionID: connectionID, nonce: nonce,
                                 capabilities: options.identity == nil ? options.capabilities & ~ssl : options.capabilities | ssl, plugin: options.plugin)
    }

    // MARK: Login

    private static func serve(_ peer: FakeConnection, _ options: Options, _ shared: Shared, _ respond: Respond) async throws {
        if let error = options.greetingError { return try await peer.send(error, sequence: 0) }
        // With TLS, the greeting and the request for TLS went by below it.
        if options.identity == nil { try await peer.send(greeting(options, connectionID: peer.id, nonce: peer.nonce), sequence: 0) }
        let login = FakeLogin(try await peer.receive())
        peer.login.withLock { $0 = login }
        try await authenticate(peer, login, options)
        peer.variables.withLock { $0.database = login.database }
        if !options.autocommit { peer.setStatus(0) }

        while true {
            let command = try await peer.receive(refusing: options.refusedLength)
            guard peer.commandSequence == 0 else { throw TestFailure("a command starts with sequence number 0") }
            switch command.first {
            case 0x01: return
            case 0x0E:
                peer.countPing()
                if peer.isStale { try await Task.sleep(for: .seconds(60)) }
                try await peer.send(FakeWire.ok(status: peer.status))
            case 0x1F where options.resets:
                shared.state.withLock { $0.statements.append((peer.id, FakeServer.reset)) }
                peer.setStatus(options.autocommit ? 2 : 0)
                peer.variables.withLock { $0 = FakeConnection.Variables(database: $0.database, characterSet: "latin1") }
                try await peer.send(FakeWire.ok(status: peer.status))
            case 0x03:
                let sql = String(decoding: command.dropFirst(), as: UTF8.self)
                shared.state.withLock { state in
                    state.statements.append((peer.id, sql))
                    state.messages.append(Data(command.dropFirst()))
                }
                if peer.isStale { try await Task.sleep(for: .seconds(60)) }
                if peer.status & 2 == 0, sql.contains(" FROM ") { peer.setStatus(peer.status | 1) }
                try await peer.answer(try await respond(sql, peer) ?? standardReply(sql, peer, options, shared))
            default: try await peer.send(FakeWire.error(1047, "Unknown command", state: "08S01"))
            }
        }
    }

    private static func authenticate(_ peer: FakeConnection, _ login: FakeLogin, _ options: Options) async throws {
        let denied = FakeWire.error(1045, "Access denied for user '\(login.username)'@'localhost' (using password: YES)", state: "28000")
        func finish(_ isRight: Bool) async throws {
            if isRight, let (code, message) = options.databaseError(login.database, peer.id) {
                try await peer.send(FakeWire.error(code, message, state: "42000"))
                throw TestFailure("no database")
            }
            try await peer.send(isRight ? FakeWire.ok() : denied)
            if !isRight { throw TestFailure("denied") }
        }
        switch options.login {
        case .refused(let code, let message):
            try await peer.send(FakeWire.error(code, message))
            throw TestFailure("refused")
        case .custom(let exchange):
            try await exchange(peer, login)
        case .nativePassword:
            try await finish(login.authentication == nativeScramble(options.password, peer.nonce))
        case .cachingSHA2(let isCached):
            try await finishSHA2(peer, login.authentication, options, isCached: isCached, finish)
        case .switching(let plugin):
            // `Protocol::AuthSwitchRequest`
            try await peer.send([0xFE] + Array(plugin.utf8) + [0] + peer.nonce + [0])
            let answer = try await peer.receive()
            switch plugin {
            case "mysql_native_password": try await finish(answer == nativeScramble(options.password, peer.nonce))
            case "mysql_clear_password": try await finish(answer == Array(options.password.utf8) + [0])
            default: try await finishSHA2(peer, answer, options, isCached: true, finish)
            }
        }
    }

    /// Fast authentication, or the full one: the password in clear inside TLS, or encrypted with the public key of the server.
    private static func finishSHA2(_ peer: FakeConnection, _ answer: [UInt8], _ options: Options, isCached: Bool,
                                   _ finish: (Bool) async throws -> Void) async throws {
        if isCached {
            let isRight = answer == sha2Scramble(options.password, peer.nonce)
            if isRight { try await peer.send([0x01, 0x03]) }
            return try await finish(isRight)
        }
        try await peer.send([0x01, 0x04])
        let reply = try await peer.receive()
        if options.identity != nil { return try await finish(reply == Array(options.password.utf8) + [0]) }
        guard reply == [0x02], let key = options.privateKey else { throw TestFailure("expected a request for the public key") }
        try await peer.send([0x01] + Array(options.publicKeyPEM.utf8))
        let secret = try await peer.receive()
        let plain = SecKeyCreateDecryptedData(key, .rsaEncryptionOAEPSHA1, Data(secret) as CFData, nil) as Data? ?? Data()
        try await finish(plain.enumerated().map { $1 ^ peer.nonce[$0 % 20] } == Array(options.password.utf8) + [0])
    }

    private static func nativeScramble(_ password: String, _ nonce: [UInt8]) -> [UInt8] {
        let stage1 = Array(Insecure.SHA1.hash(data: Data(password.utf8)))
        let stage2 = Array(Insecure.SHA1.hash(data: Data(stage1)))
        return zip(stage1, Insecure.SHA1.hash(data: Data(nonce + stage2))).map { $0 ^ $1 }
    }

    private static func sha2Scramble(_ password: String, _ nonce: [UInt8]) -> [UInt8] {
        let stage1 = Array(SHA256.hash(data: Data(password.utf8)))
        let stage2 = Array(SHA256.hash(data: Data(stage1)))
        return zip(stage1, SHA256.hash(data: Data(stage2 + nonce))).map { $0 ^ $1 }
    }

    // MARK: Statements

    /// Transactions, variables and `KILL QUERY`, as far as a session uses them.
    private static func standardReply(_ sql: String, _ peer: FakeConnection, _ options: Options, _ shared: Shared) -> FakeReply {
        let text = FakeColumn(name: "x")
        if sql.hasPrefix("SELECT CONNECTION_ID()") { return .rows([text, text, text], [["\(peer.id)", .text(options.comment), "\(options.maxAllowedPacket)"]]) }
        if sql.hasPrefix("SELECT DATABASE()") {
            return .rows([text, text, text, text, text], [peer.variables.withLock { variables in
                [variables.database.map(FakeValue.text) ?? nil, .text(variables.sqlMode ?? options.sqlMode)] + Array(repeating: .text(variables.characterSet), count: 3)
            }])
        }
        if sql == "SELECT @@sql_mode" { return .rows([text], [[.text(peer.variables.withLock { $0.sqlMode } ?? options.sqlMode)]]) }
        if sql.hasPrefix("SET SESSION sql_mode = ") || sql.hasPrefix("SET sql_mode = ") {
            peer.variables.withLock { $0.sqlMode = String(sql.split(separator: "'", omittingEmptySubsequences: false)[1]) }
        }
        if sql.hasPrefix("SET NAMES ") { peer.variables.withLock { $0.characterSet = String(sql.dropFirst(10)) } }
        if sql.hasPrefix("USE `") { peer.variables.withLock { $0.database = String(sql.dropFirst(5).dropLast()) } }
        if sql.hasPrefix("KILL QUERY ") {
            let target = shared.state.withLock { state in state.connections.first { "\($0.id)" == sql.dropFirst(11) } }
            guard let target else { return .error(1094, "Unknown thread id: \(sql.dropFirst(11))") }
            target.kill()
        }
        let autocommit = peer.status & 2
        switch sql {
        case "START TRANSACTION READ ONLY": peer.setStatus(options.confirmsReadOnly ? 0x2001 | autocommit : 1 | autocommit)
        case "START TRANSACTION", "BEGIN", "START TRANSACTION WITH CONSISTENT SNAPSHOT": peer.setStatus(1 | autocommit)
        case "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY": peer.setStatus(0x2001 | autocommit)
        case "COMMIT", "ROLLBACK": peer.setStatus(autocommit)
        case "SET SESSION autocommit = 1": peer.setStatus(2) // and commits what was open
        default: break
        }
        return .ok()
    }
}

/// The server side of one connection.
final class FakeConnection: Sendable {
    let id: UInt32
    let nonce: [UInt8]
    let login = Mutex<FakeLogin?>(nil)
    let variables: Mutex<Variables>
    private let connection: NWConnection
    private let state = Mutex(State())

    struct Variables {
        var database: String?
        var sqlMode: String?
        var characterSet = "utf8mb4"
    }

    private struct State {
        var buffer: [UInt8] = []
        var sequence: UInt8 = 0
        var lastReceived: UInt8 = 0
        var status: UInt16 = 2
        var isKilled = false
        var isStale = false
        var pings = 0
    }

    init(_ connection: NWConnection, id: UInt32, nonce: [UInt8]) {
        self.connection = connection
        self.id = id
        self.nonce = nonce
        variables = Mutex(Variables())
    }

    var status: UInt16 { state.withLock { $0.status } }
    func setStatus(_ status: UInt16) { state.withLock { $0.status = status } }
    /// Of the first part of the last message.
    var commandSequence: UInt8 { state.withLock { $0.lastReceived } }
    var usesDeprecatedEOF: Bool { login.withLock { $0.map { $0.capabilities & 1 << 24 != 0 } ?? false } }

    /// From now on it takes everything and answers nothing, like a connection that a firewall forgot.
    func goStale() { state.withLock { $0.isStale = true } }
    var isStale: Bool { state.withLock { $0.isStale } }
    func countPing() { state.withLock { $0.pings += 1 } }
    var pings: Int { state.withLock { $0.pings } }

    func kill() { state.withLock { $0.isKilled = true } }
    /// True once after a `KILL QUERY`.
    func takeKill() -> Bool { state.withLock { state in defer { state.isKilled = false }; return state.isKilled } }
    func waitForKill() async throws {
        while !takeKill() { try await Task.sleep(for: .milliseconds(2)) }
    }

    // MARK: Packets

    static func frame(_ payload: [UInt8], sequence: UInt8) -> [UInt8] { FakeWire.little(UInt64(payload.count), 3) + [sequence] + payload }

    func send(_ payload: [UInt8], sequence: UInt8? = nil) async throws { try await send([payload], sequence: sequence) }

    /// Several packets in one write.
    func send(_ payloads: [[UInt8]], sequence: UInt8? = nil) async throws {
        let bytes = state.withLock { state in
            if let sequence { state.sequence = sequence }
            var bytes: [UInt8] = []
            for var payload in payloads[...] {
                while payload.count >= 0xFF_FFFF {
                    bytes += Self.frame(Array(payload.prefix(0xFF_FFFF)), sequence: state.sequence)
                    state.sequence &+= 1
                    payload.removeFirst(0xFF_FFFF)
                }
                bytes += Self.frame(payload, sequence: state.sequence)
                state.sequence &+= 1
            }
            return bytes
        }
        try await write(bytes)
    }

    func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receive(refusing limit: Int = .max) async throws -> [UInt8] {
        var payload: [UInt8] = []
        while true {
            let header = try await take(4)
            let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16
            if payload.count + length >= limit {
                try await send(FakeWire.error(1153, "Got a packet bigger than 'max_allowed_packet' bytes", state: "08S01"), sequence: header[3] &+ 1)
                // A reset right after the error could make the system of the client discard it.
                try await Task.sleep(for: .milliseconds(200))
                throw TestFailure("the packet is too big")
            }
            payload += try await take(length)
            state.withLock { state in
                if payload.count == length { state.lastReceived = header[3] }
                state.sequence = header[3] &+ 1
            }
            if length < 0xFF_FFFF { return payload }
        }
    }

    private func take(_ count: Int) async throws -> [UInt8] {
        while true {
            let taken = state.withLock { state -> [UInt8]? in
                guard state.buffer.count >= count else { return nil }
                defer { state.buffer.removeFirst(count) }
                return Array(state.buffer.prefix(count))
            }
            if let taken { return taken }
            let received: [UInt8] = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: [UInt8](data ?? Data())) }
                }
            }
            guard !received.isEmpty else { throw TestFailure("the client hung up") }
            state.withLock { $0.buffer += received }
        }
    }

    // MARK: Answers

    func answer(_ reply: FakeReply) async throws {
        switch reply {
        case .ok(let affected, let status, let warnings, let info):
            if let status { setStatus(status) }
            try await send(FakeWire.ok(affected: affected, status: self.status, warnings: warnings, info: info))
        case .rows(let columns, let rows, let warnings):
            try await send(resultSet(columns, rows, status: status, warnings: warnings))
        case .resultSets(let sets):
            // SERVER_MORE_RESULTS_EXISTS
            try await send(sets.flatMap { resultSet($0.0, $0.1, status: status | 8) } + [FakeWire.ok(status: status)])
        case .error(let code, let message, let state):
            try await send(FakeWire.error(code, message, state: state))
        case .custom(let write):
            try await write(self)
        }
    }

    func head(_ columns: [FakeColumn]) -> [[UInt8]] {
        [FakeWire.integer(UInt64(columns.count))] + columns.map(\.payload) + (usesDeprecatedEOF ? [] : [FakeWire.eof(status: status)])
    }

    func end(status: UInt16, warnings: UInt16 = 0) -> [UInt8] {
        usesDeprecatedEOF ? FakeWire.ok(status: status, warnings: warnings, header: 0xFE) : FakeWire.eof(status: status, warnings: warnings)
    }

    private func resultSet(_ columns: [FakeColumn], _ rows: [[FakeValue]], status: UInt16, warnings: UInt16 = 0) -> [[UInt8]] {
        head(columns) + rows.map(FakeWire.row) + [end(status: status, warnings: warnings)]
    }

    /// Sends a FIN after what was written.
    func close() { connection.cancel() }
    func reset() { connection.forceCancel() }
}

/// The server side of `Protocol::SSLRequest`: greets, waits for the 32 bytes of the request and steps aside for TLS.
private final class ServerStartTLS: NWProtocolFramerImplementation {
    static let label = "FakeMySQLStartTLS"
    static let definition = NWProtocolFramer.Definition(implementation: ServerStartTLS.self)
    private static let requestLength = 4 + 32
    private let greeting: Data

    init(framer: NWProtocolFramer.Instance) { greeting = framer.options["greeting"] as? Data ?? Data() }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: greeting)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        var isRequest = false
        _ = framer.parseInput(minimumIncompleteLength: Self.requestLength, maximumLength: Self.requestLength) { bytes, _ in
            guard let bytes, bytes.count == Self.requestLength else { return 0 }
            // Length 32, sequence number 1, and CLIENT_SSL and CLIENT_PROTOCOL_41 set.
            isRequest = Array(bytes[..<4]) == [32, 0, 0, 1] && bytes[5] & 0x0A == 0x0A
            return Self.requestLength
        }
        guard isRequest else { return Self.requestLength }
        framer.markReady()
        var rest = 0
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, _ in
            rest = bytes?.count ?? 0
            return 0
        }
        if rest > 0 { _ = framer.deliverInputNoCopy(length: rest, message: .init(instance: framer), isComplete: false) }
        framer.passThroughInput()
        framer.passThroughOutput()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
