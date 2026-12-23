import DBCore
import Foundation
import Synchronization

/// The commands that a dump and a restore need, from the command reference. The value of `DUMP` is opaque for a client, so here it is any.
final class FakeRedis: Sendable {
    struct Entry: Sendable, Equatable {
        var payload: Data
        /// Milliseconds since 1970.
        var expiresAt: Int?
    }

    struct State: Sendable {
        var databases: [Int: [Data: Entry]] = [:]
        /// From this command on, the server says nothing.
        var silentFrom: String?
        var commands: [String] = []
    }

    private let shared: Shared
    let listener: Loopback

    private final class Shared: Sendable { let state = Mutex(State()) }

    /// - Parameter password: Of the default user.
    init(_ databases: [Int: [Data: Entry]] = [:], password: String? = nil) async throws {
        let shared = Shared()
        shared.state.withLock { $0.databases = databases }
        self.shared = shared
        listener = try await Loopback { try await Self.serve($0, shared, password) }
    }

    var databases: [Int: [Data: Entry]] { shared.state.withLock { $0.databases } }
    var commands: [String] { shared.state.withLock { $0.commands } }
    func beSilent(from command: String) { shared.state.withLock { $0.silentFrom = command } }

    private enum Reply {
        case simple(String), error(String), integer(Int), bulk(Data?), array([Reply])

        var bytes: Data {
            switch self {
            case .simple(let text): Data("+\(text)\r\n".utf8)
            case .error(let text): Data("-\(text)\r\n".utf8)
            case .integer(let number): Data(":\(number)\r\n".utf8)
            case .bulk(nil): Data("$-1\r\n".utf8)
            case .bulk(let data?): Data("$\(data.count)\r\n".utf8) + data + Data("\r\n".utf8)
            case .array(let items): items.reduce(Data("*\(items.count)\r\n".utf8)) { $0 + $1.bytes }
            }
        }
    }

    private static func serve(_ peer: Peer, _ shared: Shared, _ password: String?) async throws {
        var database = 0, queue: [[Data]]?, isLoggedIn = password == nil
        while true {
            var command: [Data] = []
            for _ in 0..<(Int(try await peer.readLine().dropFirst()) ?? 0) {
                let length = Int(try await peer.readLine().dropFirst()) ?? 0
                command.append(try await peer.read(length + 2).dropLast(2))
            }
            let words = command.map { String(decoding: $0, as: UTF8.self) }, name = words[0].uppercased()
            let isSilent = shared.state.withLock { state in
                state.commands.append(name)
                return state.silentFrom == name
            }
            if isSilent { try await Task.sleep(for: .seconds(60)) }
            switch name {
            case "HELLO": peer.send("-ERR unknown command 'HELLO'\r\n")
            case "AUTH":
                isLoggedIn = words.last == password
                // It repeats what it got, as a badly made proxy could.
                peer.send(isLoggedIn ? "+OK\r\n" : "-WRONGPASS invalid password \(words.last ?? "")\r\n")
            case _ where !isLoggedIn: peer.send("-NOAUTH Authentication required.\r\n")
            case "SELECT":
                database = Int(words[1]) ?? 0
                peer.send("+OK\r\n")
            case "MULTI":
                queue = []
                peer.send("+OK\r\n")
            case "EXEC":
                peer.send(Reply.array((queue ?? []).map { answer($0, database, shared) }).bytes)
                queue = nil
            case _ where queue != nil:
                queue?.append(command)
                peer.send("+QUEUED\r\n")
            default: peer.send(answer(command, database, shared).bytes)
            }
        }
    }

    private static func answer(_ command: [Data], _ database: Int, _ shared: Shared) -> Reply {
        let words = command.map { String(decoding: $0, as: UTF8.self) }
        return shared.state.withLock { state in
            let entry = command.count > 1 ? state.databases[database]?[command[1]] : nil
            switch words[0].uppercased() {
            case "INFO": return .bulk(Data("# Server\r\nredis_version:7.2.4\r\nredis_mode:standalone\r\n".utf8))
            case "SCAN": return .array([.bulk(Data("0".utf8)), .array((state.databases[database] ?? [:]).keys.sorted { $0.lexicographicallyPrecedes($1) }.map { .bulk($0) })])
            case "DBSIZE": return .integer(state.databases[database]?.count ?? 0)
            case "TIME":
                let now = Date().timeIntervalSince1970
                return .array([.bulk(Data("\(Int(now))".utf8)), .bulk(Data("0".utf8))])
            case "TYPE": return .simple(entry == nil ? "none" : "string")
            case "PEXPIRETIME": return .integer(entry.map { $0.expiresAt ?? -1 } ?? -2)
            case "DUMP": return .bulk(entry?.payload)
            case "RESTORE":
                let options = Set(words.dropFirst(4).map { $0.uppercased() })
                guard entry == nil || options.contains("REPLACE") else { return .error("BUSYKEY Target key name already exists.") }
                guard let time = Int(words[2]), time >= 0 else { return .error("ERR Invalid TTL value, must be >= 0") }
                state.databases[database, default: [:]][command[1]] = Entry(payload: command[3], expiresAt: time == 0 ? nil : time)
                return .simple("OK")
            case "CLIENT", "PING": return .simple("OK")
            default: return .error("ERR unknown command '\(words[0])'")
            }
        }
    }
}
