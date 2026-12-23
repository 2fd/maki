import DBCore
import Foundation
import Synchronization

/// The smallest conversation that each of the other drivers accepts as a server.
enum FakeServers {
    static func listener(for engine: Engine) async throws -> FakeListener {
        switch engine {
        case .postgres: try await FakePostgres().listener
        case .mysql: try await mySQL()
        case .redis: try await redis()
        case .memcached: try await memcached()
        case .mongodb: try await FakeMongo().listener
        case .sqlite, .bigquery: throw DBError.unsupported("They have no servers.")
        }
    }

    // MARK: MySQL

    /// `Protocol::HandshakeV10`. `offersTLS` sets the capability SSL.
    static func mySQLGreeting(offersTLS: Bool = false) -> [UInt8] {
        // Protocol 4.1, transactions, native password and authentication plugins.
        let capabilities: UInt32 = 1 << 9 | 1 << 13 | 1 << 15 | 1 << 19 | (offersTLS ? 1 << 11 : 0)
        let nonce = [UInt8](repeating: 65, count: 20)
        let start: [UInt8] = [10] + Array("8.4.5\0".utf8) + UInt32(7).littleEndianBytes + nonce[0..<8] + [0]
        let settings: [UInt8] = capabilities.littleEndianBytes[0..<2] + [45, 2, 0] + capabilities.littleEndianBytes[2..<4] + [21]
        return start + settings + [UInt8](repeating: 0, count: 10) + nonce[8...] + [0] + Array("mysql_native_password\0".utf8)
    }

    static func mySQLPacket(_ payload: [UInt8], sequence: UInt8) -> [UInt8] {
        UInt32(payload.count).littleEndianBytes[0..<3] + [sequence] + payload
    }

    private static func mySQL() async throws -> FakeListener {
        let ok: [UInt8] = [0, 0, 0, 2, 0, 0, 0], unknown = [0xFF] + UInt16(1193).littleEndianBytes + Array("#HY000Unknown system variable".utf8)
        return try await FakeListener { peer in
            func receive() async throws -> [UInt8] {
                let head = try await peer.read(4)
                return try await peer.read(Int(head[0]) | Int(head[1]) << 8 | Int(head[2]) << 16)
            }
            peer.send(mySQLPacket(mySQLGreeting(), sequence: 0))
            _ = try await receive()
            peer.send(mySQLPacket(ok, sequence: 2))
            while case let command = try await receive(), command.first != 1 {
                let isPing = command.first == 14, isSetting = String(decoding: command.dropFirst(), as: UTF8.self).hasPrefix("SET")
                peer.send(mySQLPacket(isPing || isSetting ? ok : unknown, sequence: 1))
            }
        }
    }

    // MARK: Redis

    /// RESP2. `GET endless` never gets an answer; any other `GET` returns the database number and the key.
    static func redis() async throws -> FakeListener {
        try await FakeListener { peer in
            var database = "0"
            while true {
                var command: [String] = []
                for _ in 0..<(Int(try await peer.readLine().dropFirst()) ?? 0) {
                    let length = Int(try await peer.readLine().dropFirst()) ?? 0
                    command.append(String(decoding: try await peer.read(length + 2).dropLast(2), as: UTF8.self))
                }
                switch command.first?.uppercased() {
                case "HELLO": peer.send("-ERR unknown command 'HELLO'\r\n")
                case "INFO": peer.send(bulk("# Server\r\nredis_version:7.2.4\r\nredis_mode:standalone\r\n"))
                case "PING": peer.send("+PONG\r\n")
                case "GET" where command[1] == "endless": break
                case "GET": peer.send(bulk("\(database):\(command[1])"))
                case "SELECT":
                    database = command[1]
                    peer.send("+OK\r\n")
                default: peer.send("+OK\r\n")
                }
            }
        }
    }

    private static func bulk(_ text: String) -> String { "$\(text.utf8.count)\r\n\(text)\r\n" }

    // MARK: Memcached

    private static func memcached() async throws -> FakeListener {
        try await FakeListener { peer in
            while case let line = try await peer.readLine() { peer.send(line == "version" ? "VERSION 1.6.21\r\n" : "END\r\n") }
        }
    }
}

/// Answers the handshake of MongoDB, with its own framing and a BSON writer for the few types it needs:
/// https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/
final class FakeMongo: Sendable {
    /// The part of a replica set that a member plays. The hosts are the ones that the set tells its clients.
    struct Member: Sendable {
        var set: String
        var isPrimary: Bool
        var hosts: [String]
        var primary: String?
    }

    let listener: FakeListener
    /// `nil` is a standalone server. Set after the ports of every member are known.
    var member: Member? {
        get { shared.member.withLock { $0 } }
        set { shared.member.withLock { $0 = newValue } }
    }
    /// The names of the commands that arrived.
    var commands: [String] { shared.commands.withLock { $0 } }

    private final class Shared: Sendable {
        let member = Mutex<Member?>(nil)
        let commands = Mutex<[String]>([])
    }
    private let shared = Shared()

    init() async throws {
        let shared = shared
        listener = try await FakeListener { peer in
            while true {
                let header = try await peer.read(16)
                let length = Int(UInt32(bigEndianBytes: header[0..<4].reversed()))
                let message = try await peer.read(length - 16)
                // Flags, kind of section, length of the document and type of its first field, whose name is the command.
                let name = String(decoding: message.dropFirst(10).prefix { $0 != 0 }, as: UTF8.self)
                shared.commands.withLock { $0.append(name) }
                let answer: [UInt8] = switch name {
                case "isMaster": Self.hello(shared.member.withLock { $0 })
                case "buildInfo": Self.string("version", "8.0.4")
                default: []
                }
                let document = Self.document(answer + Self.number("ok", 1))
                peer.send(UInt32(21 + document.count).littleEndianBytes + UInt32(1).littleEndianBytes + header[4..<8]
                    + UInt32(2013).littleEndianBytes + UInt32(0).littleEndianBytes + [0] + document)
            }
        }
    }

    private static func hello(_ member: Member?) -> [UInt8] {
        let version = number("maxWireVersion", 25)
        guard let member else { return version + bool("ismaster", true) }
        let hosts = document(member.hosts.enumerated().flatMap { string("\($0.offset)", $0.element) })
        return version + bool("ismaster", member.isPrimary) + bool("secondary", !member.isPrimary) + string("setName", member.set)
            + field(4, "hosts", hosts) + (member.primary.map { string("primary", $0) } ?? [])
    }

    private static func document(_ fields: [UInt8]) -> [UInt8] { UInt32(fields.count + 5).littleEndianBytes + fields + [0] }
    private static func field(_ type: UInt8, _ name: String, _ value: [UInt8]) -> [UInt8] { [type] + Array(name.utf8) + [0] + value }
    private static func number(_ name: String, _ value: Int32) -> [UInt8] { field(16, name, value.littleEndianBytes) }
    private static func bool(_ name: String, _ value: Bool) -> [UInt8] { field(8, name, [value ? 1 : 0]) }
    private static func string(_ name: String, _ value: String) -> [UInt8] {
        field(2, name, UInt32(value.utf8.count + 1).littleEndianBytes + Array(value.utf8) + [0])
    }
}
