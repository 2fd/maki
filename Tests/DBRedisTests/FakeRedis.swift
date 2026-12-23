import DBCore
import Foundation
import Network
import Synchronization

/// An in-memory Redis for tests, on a loopback port. It is written from the protocol specification and the command
/// reference at redis.io, and shares no code with the client: it has its own reader and its own `Wire` encoder.
final class FakeRedis: Sendable {
    struct Setup: Sendable {
        var version = "7.4.0"
        /// Password of the default user (`requirepass`).
        var password: String?
        /// ACL users and their passwords.
        var users: [String: String] = [:]
        /// More lines for the server section of `INFO`.
        var extraInfo = ""
        var mode = "standalone"
        /// Databases, as in the configuration file; `nil` forbids `CONFIG`.
        var databases: Int? = 16
        /// Commands that this server lacks, in uppercase.
        var missing: Set<String> = []
        /// Commands that the user may not run, in uppercase.
        var forbidden: Set<String> = []
        /// Sent as soon as a client connects, before hanging up.
        var farewell: String?
        /// Repeats the last element of each page of a scan, which the reference allows.
        var repeatsInScans = false
        /// How far its clock is from the real one, in milliseconds.
        var clockOffset = 0
        /// Whether it knows the types that modules add.
        var hasModules = true
        /// Keys that start with this are out of the reach of the user.
        var forbiddenPrefix: String?
        /// Keys that start with this are in another node of the cluster.
        var movedPrefix: String?
        /// Refuses more keys, as when the memory is full.
        var maximumKeys: Int?
        /// Flags in `COMMAND INFO` that differ from the real ones.
        var flags: [String: [String]] = [:]

        /// 7.4 → 704
        var number: Int {
            let parts = version.split(separator: ".").compactMap { Int($0) }
            return parts[0] * 100 + parts[1]
        }
    }

    /// Replaces what a command does.
    enum Behavior: Sendable {
        case raw(Data)
        /// Each part travels alone.
        case parts([Data])
        case silence
        /// Runs the command, sends these bytes and hangs up.
        case hangUp(after: Data)
        /// Changes the data right before the command runs, as another client would.
        case interference(@Sendable (inout Keyspace) -> Void)
    }

    private struct State {
        var log: [[String]] = []
        var behaviors: [String: Behavior] = [:]
        /// How many times each command still does its usual work before its behavior starts.
        var skips: [String: Int] = [:]
        var connections: [NWConnection] = []
        var keyspace = Keyspace()
    }

    let setup: Setup
    let endpoint: HostPort
    private let listener: NWListener
    private let shared: Shared

    private final class Shared: Sendable {
        let state = Mutex(State())
    }

    init(_ setup: Setup = Setup()) async throws {
        let parameters = NWParameters(tls: nil)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "FakeRedis")
        let shared = Shared()
        listener.newConnectionHandler = { connection in
            shared.state.withLock { $0.connections.append(connection) }
            connection.start(queue: queue)
            Task { try? await Self.serve(connection, setup, shared) }
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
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
        self.setup = setup
        self.listener = listener
        self.shared = shared
        endpoint = HostPort(host: "127.0.0.1", port: port)
    }

    deinit {
        listener.cancel()
        dropClients()
    }

    // MARK: Control from the tests

    private static let maximumLogged = 1000
    /// Every command received, in order. Bytes that are not UTF-8 are repaired, and long arguments are cut.
    var log: [[String]] { shared.state.withLock { $0.log } }
    var names: [String] { log.map { $0[0] } }
    var connectionCount: Int { shared.state.withLock { $0.connections.count } }
    var keyspace: Keyspace {
        get { shared.state.withLock { $0.keyspace } }
        set { shared.state.withLock { $0.keyspace = newValue } }
    }

    /// - Parameter skipped: How many times the command does its usual work first.
    func on(_ command: String, after skipped: Int = 0, _ behavior: Behavior?) {
        shared.state.withLock { ($0.behaviors[command], $0.skips[command]) = (behavior, skipped) }
    }
    func on(_ command: String, reply: String) { on(command, .raw(Data(reply.utf8))) }
    func clearLog() { shared.state.withLock { $0.log = [] } }

    /// Hangs up on everyone, as a restart does.
    func dropClients() {
        for connection in shared.state.withLock({ $0.connections }) { connection.forceCancel() }
    }

    /// Waits until a command arrives, for tests that act while the client waits for its reply.
    func waitFor(_ command: String, times: Int = 1) async throws {
        for _ in 0..<500 {
            if names.count(where: { $0 == command }) >= times { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw FakeFailure("\(command) never arrived")
    }

    // MARK: Serving

    private static func serve(_ connection: NWConnection, _ setup: Setup, _ shared: Shared) async throws {
        if let farewell = setup.farewell {
            try await send(Data(farewell.utf8), to: connection)
            connection.cancel()
            return
        }
        var client = Keyspace.Client(isLoggedIn: setup.password == nil)
        var reader = CommandReader()
        while true {
            let bytes = try await receive(from: connection)
            guard !bytes.isEmpty else { return }
            reader.pending.append(bytes)
            while let command = try reader.next() {
                let (reply, behavior) = shared.state.withLock { state -> (Data, Behavior?) in
                    state.log.append(command.map { String(decoding: $0.prefix(Self.maximumLogged), as: UTF8.self) })
                    let name = String(decoding: command[0], as: UTF8.self).uppercased()
                    let skips = state.skips[name] ?? 0
                    let behavior = skips == 0 ? state.behaviors[name] : nil
                    state.skips[name] = max(0, skips - 1)
                    if case .interference(let change) = behavior { change(&state.keyspace) }
                    let reply = state.keyspace.run(command, setup: setup, client: &client)
                    return (reply.encoded(version: client.protocolVersion), behavior)
                }
                switch behavior {
                case nil, .interference: try await send(reply, to: connection)
                case .raw(let bytes): try await send(bytes, to: connection)
                case .parts(let parts):
                    for part in parts {
                        try await send(part, to: connection)
                        await Task.yield()
                    }
                case .silence: break
                case .hangUp(let bytes):
                    if !bytes.isEmpty { try await send(bytes, to: connection) }
                    connection.cancel()
                    return
                }
            }
        }
    }

    private static func send(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private static func receive(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }
}

struct FakeFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// "Clients send commands to the Redis server as RESP arrays" of bulk strings.
private struct CommandReader {
    var pending = Data()

    mutating func next() throws -> [Data]? {
        var rest = pending[...]
        guard let count = try header("*", &rest) else { return nil }
        var arguments: [Data] = []
        for _ in 0..<count {
            guard let length = try header("$", &rest) else { return nil }
            guard rest.count >= length + 2 else { return nil }
            arguments.append(Data(rest.prefix(length)))
            guard rest.dropFirst(length).prefix(2) == Data("\r\n".utf8) else { throw FakeFailure("a bulk string without its end") }
            rest = rest.dropFirst(length + 2)
        }
        pending = Data(rest)
        return arguments
    }

    private func header(_ type: Character, _ rest: inout Data) throws -> Int? {
        guard let end = rest.range(of: Data("\r\n".utf8)) else { return nil }
        let line = String(decoding: rest[rest.startIndex..<end.lowerBound], as: UTF8.self)
        guard line.first == type, let number = Int(line.dropFirst()), number >= 0 else { throw FakeFailure("expected \(type), got \(line)") }
        rest = rest[end.upperBound...]
        return number
    }
}

/// A reply of the fake server, encoded as the specification says for each protocol version.
enum Wire: Sendable {
    case simple(String)
    case error(String)
    case integer(Int)
    case bulk(Data)
    case text(String)
    case verbatim(String)
    case double(String)
    case array([Wire])
    case map([(Wire, Wire)])
    case set([Wire])
    /// RESP2 has a flat list with text scores; RESP3 has pairs with double scores.
    case scored([(member: Data, score: String)])
    case null
    /// "The encoding of a null array is that of an array with the length of -1."
    case nullArray

    static let ok = Wire.simple("OK")

    func encoded(version: Int) -> Data {
        var output = Data()
        func add(_ text: String) { output.append(Data(text.utf8)) }
        switch self {
        case .simple(let text): add("+\(text)\r\n")
        // An error is one line, so the server takes out the line ends of the arguments that it repeats.
        case .error(let text): add("-\(String(text.unicodeScalars.map { $0 == "\r" || $0 == "\n" ? " " : Character($0) }))\r\n")
        case .integer(let value): add(":\(value)\r\n")
        case .text(let text): return Wire.bulk(Data(text.utf8)).encoded(version: version)
        case .bulk(let data):
            add("$\(data.count)\r\n")
            output.append(data)
            add("\r\n")
        case .verbatim(let text):
            guard version == 3 else { return Wire.text(text).encoded(version: version) }
            add("=\(text.utf8.count + 4)\r\ntxt:\(text)\r\n")
        case .double(let text):
            guard version == 3 else { return Wire.text(text).encoded(version: version) }
            add(",\(text)\r\n")
        case .array(let items):
            add("*\(items.count)\r\n")
            for item in items { output.append(item.encoded(version: version)) }
        case .set(let items):
            add("\(version == 3 ? "~" : "*")\(items.count)\r\n")
            for item in items { output.append(item.encoded(version: version)) }
        case .map(let pairs):
            add(version == 3 ? "%\(pairs.count)\r\n" : "*\(pairs.count * 2)\r\n")
            for (key, value) in pairs {
                output.append(key.encoded(version: version))
                output.append(value.encoded(version: version))
            }
        case .scored(let members):
            let pairs = members.map { [Wire.bulk($0.member), .double($0.score)] }
            return Wire.array(version == 3 ? pairs.map { .array($0) } : pairs.flatMap { $0 }).encoded(version: version)
        case .null: add(version == 3 ? "_\r\n" : "$-1\r\n")
        case .nullArray: add(version == 3 ? "_\r\n" : "*-1\r\n")
        }
        return output
    }
}
