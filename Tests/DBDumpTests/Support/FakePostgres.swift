import DBCore
import Foundation
import Synchronization

/// Simple queries and the rows of a COPY, as https://www.postgresql.org/docs/17/protocol-flow.html tells them.
final class FakePostgres: Sendable {
    struct Log: Sendable {
        /// Without the ones of the driver.
        var statements: [String] = []
        var copied = Data()
        var goodbyes = 0
    }

    private final class Shared: Sendable { let log = Mutex(Log()) }
    private let shared = Shared()
    let listener: Loopback
    var log: Log { shared.log.withLock { $0 } }

    /// - Parameters:
    ///   - failing: A statement that starts like this is an error.
    ///   - tables: Schema, name, kind, rows, size and comment of each table.
    init(version: String = "17.2", failing: String? = nil, tables: [[String?]] = []) async throws {
        let shared = shared
        listener = try await Loopback { try await Self.serve($0, shared, version, failing, tables) }
    }

    private static func serve(_ peer: Peer, _ shared: Shared, _ version: String, _ failing: String?, _ tables: [[String?]]) async throws {
        while true {
            let body = try await peer.read(Int(UInt32(bigEndianBytes: try await peer.read(4))) - 4)
            switch UInt32(bigEndianBytes: body.prefix(4)) {
            case 80_877_103: peer.send("N") // SSLRequest
            case 80_877_102: return // CancelRequest
            default: return try await serveSession(peer, shared, version, failing, tables)
            }
        }
    }

    private static func serveSession(_ peer: Peer, _ shared: Shared, _ version: String, _ failing: String?, _ tables: [[String?]]) async throws {
        peer.send(message("R", UInt32(0).bigEndianBytes))
        for (name, value) in [("server_version", version), ("client_encoding", "UTF8"), ("standard_conforming_strings", "on")] {
            peer.send(message("S", Array("\(name)\0\(value)\0".utf8)))
        }
        peer.send(message("K", [0, 0, 0, 1, 0, 0, 0, 2]))
        var status = "I"
        while true {
            peer.send(message("Z", Array(status.utf8)))
            var (type, body) = try await receive(peer)
            while type == "S" { (type, body) = try await receive(peer) }
            if type == "X" { return shared.log.withLock { $0.goodbyes += 1 } }
            for statement in String(decoding: body.dropLast(), as: UTF8.self).split(separator: "; ").map(String.init) {
                shared.log.withLock { $0.statements.append(statement) }
                if let failing, statement.hasPrefix(failing) {
                    peer.send(message("E", Array("SERROR\0VERROR\0C42P07\0Mrelation already exists\0\0".utf8)))
                    if status == "T" { status = "E" }
                    break
                }
                let verb = statement.prefix { $0 != " " }
                switch verb {
                case "BEGIN": status = "T"
                case "COMMIT", "ROLLBACK": status = "I"
                default: break
                }
                switch verb {
                case "COPY" where statement.contains(" TO stdout"): sendRows(peer)
                case "COPY": try await copyRows(peer, shared)
                case "SHOW": peer.send(table([["on"]]))
                case "SELECT" where statement.contains("version()"): peer.send(table([["PostgreSQL \(version) on aarch64-apple-darwin", "shop"]]))
                case "SELECT" where statement.contains("count(CASE WHEN c.relkind"): peer.send(table([["1", "1", "0"]]))
                case "WITH", "SELECT": peer.send(table(tables))
                default: peer.send(message("C", Array("\(verb)\0".utf8)))
                }
            }
        }
    }

    /// What a COPY gives, whatever the table is.
    static let rows = ["1\tana; it's\n", "2\t\\N\n"]

    private static func sendRows(_ peer: Peer) {
        peer.send(message("H", [0, 0, 0]) + rows.flatMap { message("d", Array($0.utf8)) } + message("c", []) + message("C", Array("COPY \(rows.count)\0".utf8)))
    }

    private static func copyRows(_ peer: Peer, _ shared: Shared) async throws {
        peer.send(message("G", [0, 0, 0]))
        while case let (type, body) = try await receive(peer), type != "c" {
            if type == "d" { shared.log.withLock { $0.copied += body } }
        }
        peer.send(message("C", Array("COPY 2\0".utf8)))
    }

    private static func receive(_ peer: Peer) async throws -> (type: String, body: Data) {
        let head = try await peer.read(5)
        return (String(decoding: head.prefix(1), as: UTF8.self), try await peer.read(Int(UInt32(bigEndianBytes: head.dropFirst())) - 4))
    }

    private static func message(_ type: String, _ body: [UInt8]) -> [UInt8] { Array(type.utf8) + UInt32(body.count + 4).bigEndianBytes + body }

    /// Every column is a text.
    private static func table(_ rows: [[String?]]) -> [UInt8] {
        // Table, attribute, type `text`, size, modifier and format.
        let type = UInt32(0).bigEndianBytes + UInt16(0).bigEndianBytes + UInt32(25).bigEndianBytes
        let shape = Int16(-1).bigEndianBytes + Int32(-1).bigEndianBytes + UInt16(0).bigEndianBytes
        let columns = (0..<(rows.first?.count ?? 1)).flatMap { Array("c\($0)\0".utf8) + type + shape }
        let count = UInt16(rows.first?.count ?? 1).bigEndianBytes
        let values = rows.flatMap { row in
            message("D", count + row.flatMap { (value: String?) -> [UInt8] in value.map { UInt32($0.utf8.count).bigEndianBytes + Array($0.utf8) } ?? Int32(-1).bigEndianBytes })
        }
        return message("T", count + columns) + values + message("C", Array("SELECT \(rows.count)\0".utf8))
    }
}
