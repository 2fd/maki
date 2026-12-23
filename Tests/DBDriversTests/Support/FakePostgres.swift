import DBCore
import Foundation
import Synchronization

/// Enough of https://www.postgresql.org/docs/17/protocol-message-formats.html to log in and run simple queries.
final class FakePostgres: Sendable {
    /// Text of a query that only ends when it is cancelled.
    static let endless = "SELECT endless"
    static let banner = "PostgreSQL 17.2 on x86_64-pc-linux-gnu, compiled by gcc"

    private struct Record {
        var queries: [String] = []
        /// Process and secret of each cancel request.
        var cancelKeys: [[UInt8]] = []
        var databases: [String] = []
        var goodbyes = 0
    }

    private final class Log: Sendable {
        let record = Mutex(Record())
    }

    private let log = Log()
    let listener: FakeListener
    var port: Int { listener.port }
    /// Texts of the user, without the ones of the driver.
    var queries: [String] { log.record.withLock { $0.queries }.filter { !$0.contains("pg_catalog.version()") } }
    var cancelCount: Int { log.record.withLock { $0.cancelKeys.count } }
    /// The database of each login.
    var databases: [String] { log.record.withLock { $0.databases } }

    /// Sessions that ended with Terminate and not by hanging up.
    var goodbyeCount: Int { log.record.withLock { $0.goodbyes } }

    /// - Parameter password: Asked for in clear text when there is one.
    init(password: String? = nil) async throws {
        let log = log
        listener = try await FakeListener { try await Self.serve($0, log, password) }
    }

    private static func serve(_ peer: Peer, _ log: Log, _ password: String?) async throws {
        while true {
            let length = Int(UInt32(bigEndianBytes: try await peer.read(4)))
            let body = try await peer.read(length - 4), code = UInt32(bigEndianBytes: body.prefix(4))
            switch code {
            case 80_877_103: peer.send("N") // SSLRequest
            case 80_877_102: return log.record.withLock { $0.cancelKeys.append(Array(body.dropFirst(4))) }
            default:
                let fields = body.dropFirst(4).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                let index = fields.firstIndex(of: "database").map { $0 + 1 }
                return try await serveSession(peer, log, password, user: fields[1], database: index.map { fields[$0] } ?? fields[1])
            }
        }
    }

    private static func serveSession(_ peer: Peer, _ log: Log, _ password: String?, user: String, database: String) async throws {
        if let password {
            peer.send(message("R", UInt32(3).bigEndianBytes))
            let (_, answer) = try await receive(peer)
            guard answer == Array(password.utf8) + [0] else {
                return peer.send(message("E", error("28P01", "password authentication failed for user \"\(user)\"")))
            }
        }
        let key = (0..<8).map { _ in UInt8.random(in: 0...255) }
        log.record.withLock { $0.databases.append(database) }
        peer.send(message("R", UInt32(0).bigEndianBytes))
        for (name, value) in [("server_version", "17.2"), ("client_encoding", "UTF8"), ("standard_conforming_strings", "on")] {
            peer.send(message("S", Array(name.utf8) + [0] + Array(value.utf8) + [0]))
        }
        peer.send(message("K", key))
        var status = "I"
        while true {
            peer.send(message("Z", Array(status.utf8)))
            let (type, body) = try await receive(peer)
            if type == "S" { continue } // Sync
            if type == "X" { return log.record.withLock { $0.goodbyes += 1 } }
            guard type == "Q" else { return }
            let text = String(decoding: body.dropLast(), as: UTF8.self)
            log.record.withLock { $0.queries.append(text) }
            switch text {
            case "BEGIN":
                status = "T"
                peer.send(message("C", Array("BEGIN\0".utf8)))
            case endless:
                func cancels() -> Int { log.record.withLock { $0.cancelKeys.count { $0 == key } } }
                let before = cancels()
                while cancels() == before { try await Task.sleep(for: .milliseconds(5)) }
                peer.send(message("E", error("57014", "canceling statement due to user request")))
            default: peer.send(row(text.contains("pg_catalog.version()") ? [banner, database] : ["1"]))
            }
        }
    }

    private static func receive(_ peer: Peer) async throws -> (type: String, body: [UInt8]) {
        let head = try await peer.read(5)
        return (String(decoding: head.prefix(1), as: UTF8.self), try await peer.read(Int(UInt32(bigEndianBytes: head.dropFirst())) - 4))
    }

    private static func message(_ type: String, _ body: [UInt8]) -> [UInt8] {
        Array(type.utf8) + UInt32(body.count + 4).bigEndianBytes + body
    }

    private static func error(_ code: String, _ text: String) -> [UInt8] {
        [("S", "ERROR"), ("V", "ERROR"), ("C", code), ("M", text)].flatMap { Array("\($0.0)\($0.1)\0".utf8) } + [0]
    }

    /// A result with one row of texts.
    private static func row(_ values: [String]) -> [UInt8] {
        let count = UInt16(values.count).bigEndianBytes
        // Table, attribute, type `text`, size, modifier and format.
        let type = UInt32(0).bigEndianBytes + UInt16(0).bigEndianBytes + UInt32(25).bigEndianBytes
        let shape = Int16(-1).bigEndianBytes + Int32(-1).bigEndianBytes + UInt16(0).bigEndianBytes
        let columns = values.indices.flatMap { Array("c\($0)\0".utf8) + type + shape }
        let data = values.flatMap { UInt32($0.utf8.count).bigEndianBytes + Array($0.utf8) }
        return message("T", count + columns) + message("D", count + data) + message("C", Array("SELECT 1\0".utf8))
    }
}
