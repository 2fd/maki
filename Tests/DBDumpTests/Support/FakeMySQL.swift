import DBCore
import Foundation
import Synchronization

/// Text queries, as https://dev.mysql.com/doc/dev/mysql-server/latest/PAGE_PROTOCOL.html tells them. It has one table, and notes what it is asked to change.
final class FakeMySQL: Sendable {
    struct Table: Sendable {
        var name = "users"
        var definition = "CREATE TABLE `users` (\n  `id` int NOT NULL,\n  `name` varchar(50) DEFAULT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB"
        var rows: [[String?]] = [["1", "Ana; O'Hara \\ 🦆\n"], ["2", nil]]
    }

    private final class Shared: Sendable { let statements = Mutex<[Data]>([]) }
    private let shared = Shared()
    let listener: Loopback

    /// - Parameter failing: A statement that starts like this is an error.
    init(_ table: Table = Table(), failing: String? = nil) async throws {
        let shared = shared
        listener = try await Loopback { try await Self.serve($0, shared, table, failing) }
    }

    /// Without questions and settings.
    var changes: [String] {
        shared.statements.withLock { $0 }.map { String(decoding: $0, as: UTF8.self) }.filter { ["CREATE", "INSERT", "DROP", "TRUNCATE", "ALTER"].contains($0.prefix { $0 != " " }) }
    }

    private static func serve(_ peer: Peer, _ shared: Shared, _ table: Table, _ failing: String?) async throws {
        func receive() async throws -> Data {
            let head = try await peer.read(4)
            return try await peer.read(Int(head[0]) | Int(head[1]) << 8 | Int(head[2]) << 16)
        }
        // Protocol 4.1, transactions, native password and authentication plugins.
        let capabilities = (UInt32(1 << 9 | 1 << 13 | 1 << 15) | 1 << 19).littleEndianBytes, nonce = [UInt8](repeating: 65, count: 20)
        let start: [UInt8] = [10] + Array("8.4.5\0".utf8) + UInt32(7).littleEndianBytes + nonce[0..<8] + [0]
        let settings: [UInt8] = capabilities[0..<2] + [45, 2, 0] + capabilities[2..<4] + [21]
        let greeting = start + settings + [UInt8](repeating: 0, count: 10)
        peer.send(packet(greeting + nonce[8...] + [0] + Array("mysql_native_password\0".utf8), 0))
        _ = try await receive()
        peer.send(packet(ok(status: 2), 2))
        var isInTransaction = false
        while case let command = try await receive(), let code = command.first, code != 1 {
            guard code == 3 else { peer.send(packet(ok(status: 2), 1)); continue }
            let text = String(decoding: command.dropFirst(), as: UTF8.self)
            shared.statements.withLock { $0.append(command.dropFirst()) }
            if text.hasPrefix("START TRANSACTION") { isInTransaction = true } else if ["COMMIT", "ROLLBACK"].contains(text) { isInTransaction = false }
            let status: UInt16 = isInTransaction ? 3 : 2
            if let failing, text.hasPrefix(failing) {
                peer.send(packet([0xFF] + UInt16(1050).littleEndianBytes + Array("#42S01Table already exists".utf8), 1))
            } else if let rows = answer(to: text, table) {
                peer.send(result(rows, status))
            } else {
                peer.send(packet(ok(affected: text.hasPrefix("INSERT") ? 2 : 0, status: status), 1))
            }
        }
    }

    /// `nil` for what is not a question.
    private static func answer(to text: String, _ table: Table) -> [[String?]]? {
        if text.hasPrefix("SELECT DATABASE()") { return [["shop", "", "utf8mb4", "utf8mb4", "utf8mb4"]] }
        if text.hasPrefix("SELECT CONNECTION_ID()") { return [["7", "MySQL Community Server - GPL", "67108864"]] }
        if text == "SELECT @@lower_case_table_names" { return [["0"]] }
        if text.hasPrefix("SELECT TABLE_NAME, TABLE_TYPE, ENGINE") { return [[table.name, "BASE TABLE", "InnoDB"]] }
        if text.contains("information_schema.ENGINES") { return [["InnoDB", "YES"]] }
        if text.hasPrefix("SHOW GRANTS") { return [["GRANT ALL PRIVILEGES ON *.* TO `ana`@`%`"]] }
        if text.hasPrefix("SELECT CURRENT_ROLE()") { return [["NONE"]] }
        if text.hasPrefix("SHOW FIELDS") { return [["id", "int", "NO", "PRI", nil, ""], ["name", "varchar(50)", "YES", "", nil, ""]] }
        if text.hasPrefix("SHOW CREATE TABLE") { return [[table.name, table.definition]] }
        if text.hasPrefix("SELECT"), text.hasSuffix(" FROM `\(table.name)`") { return table.rows }
        return text.hasPrefix("SELECT") || text.hasPrefix("SHOW") ? [] : nil
    }

    private static func ok(affected: UInt8 = 0, status: UInt16) -> [UInt8] { [0, affected, 0] + status.littleEndianBytes + [0, 0] }
    private static func packet(_ payload: [UInt8], _ sequence: UInt8) -> [UInt8] { UInt32(payload.count).littleEndianBytes[0..<3] + [sequence] + payload }

    /// `string<lenenc>`, which is enough for up to 64 KB.
    private static func string(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return (bytes.count < 251 ? [UInt8(bytes.count)] : [0xFC] + UInt16(bytes.count).littleEndianBytes) + bytes
    }

    /// Every column is a text, with the same name.
    private static func result(_ rows: [[String?]], _ status: UInt16) -> [UInt8] {
        let count = rows.first?.count ?? 1, end: [UInt8] = [0xFE, 0, 0] + status.littleEndianBytes
        // The driver looks for the definition of a table by this name, and for everything else by its place.
        let column: [UInt8] = ["def", "shop", "t", "t", "Create Table", "x"].flatMap(string) + [0x0C, 255, 0] + UInt32(1020).littleEndianBytes + [253, 0, 0, 0, 0, 0]
        let values = rows.map { row in row.flatMap { (value: String?) -> [UInt8] in value.map(string) ?? [0xFB] } }
        let payloads: [[UInt8]] = [[UInt8(count)]] + Array(repeating: column, count: count) + [end] + values + [end]
        return payloads.enumerated().flatMap { packet($0.element, UInt8(truncatingIfNeeded: $0.offset + 1)) }
    }
}
