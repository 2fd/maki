import Foundation

/// Packets as a server writes them. Written from the protocol documentation (dev.mysql.com/doc/dev/mysql-server, pages
/// `page_protocol_basic_*`, `page_protocol_connection_phase_*` and `page_protocol_com_query_response_*`), and not from the client,
/// so that a mistake in one is not hidden by the same mistake in the other.
enum FakeWire {
    static func little(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> UInt64($0 * 8) & 0xFF) } }

    /// `int<lenenc>`
    static func integer(_ value: UInt64) -> [UInt8] {
        if value < 251 { return [UInt8(value)] }
        if value < 1 << 16 { return [0xFC] + little(value, 2) }
        if value < 1 << 24 { return [0xFD] + little(value, 3) }
        return [0xFE] + little(value, 8)
    }

    /// `string<lenenc>`
    static func string(_ bytes: [UInt8]) -> [UInt8] { integer(UInt64(bytes.count)) + bytes }
    static func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }

    static func ok(affected: UInt64 = 0, insertID: UInt64 = 0, status: UInt16 = 2, warnings: UInt16 = 0, info: String = "", header: UInt8 = 0) -> [UInt8] {
        [header] + integer(affected) + integer(insertID) + little(UInt64(status), 2) + little(UInt64(warnings), 2) + (info.isEmpty ? [] : string(info))
    }

    static func eof(status: UInt16 = 2, warnings: UInt16 = 0) -> [UInt8] { [0xFE] + little(UInt64(warnings), 2) + little(UInt64(status), 2) }

    static func error(_ code: UInt16, _ message: String, state: String = "HY000") -> [UInt8] {
        [0xFF] + little(UInt64(code), 2) + Array("#\(state)\(message)".utf8)
    }

    static func row(_ values: [FakeValue]) -> [UInt8] {
        values.flatMap { value -> [UInt8] in
            switch value {
            case .null: [0xFB]
            case .text(let text): string(text)
            case .bytes(let bytes): string(bytes)
            }
        }
    }

    /// `Protocol::HandshakeV10`
    static func greeting(version: String, connectionID: UInt32, nonce: [UInt8], capabilities: UInt32, plugin: String, status: UInt16 = 2) -> [UInt8] {
        [10] + Array(version.utf8) + [0] + little(UInt64(connectionID), 4) + nonce[..<8] + [0] + little(UInt64(capabilities), 2) + [0xFF]
            + little(UInt64(status), 2) + little(UInt64(capabilities >> 16), 2) + [UInt8(nonce.count + 1)] + [UInt8](repeating: 0, count: 10)
            + nonce[8...] + [0] + Array(plugin.utf8) + [0]
    }
}

enum FakeValue: Sendable, ExpressibleByStringLiteral, ExpressibleByNilLiteral, ExpressibleByStringInterpolation {
    case null, text(String), bytes([UInt8])
    init(stringLiteral value: String) { self = .text(value) }
    init(nilLiteral: ()) { self = .null }
}

/// `Protocol::ColumnDefinition41`
struct FakeColumn: Sendable {
    var name: String
    /// `enum_field_types`
    var type: UInt8 = 253
    var length: UInt32 = 1020
    /// 255 is utf8mb4_0900_ai_ci and 63 is binary.
    var characterSet: UInt16 = 255
    var flags: UInt16 = 0
    var decimals: UInt8 = 0

    var payload: [UInt8] {
        ["def", "shop", "t", "t", name, name].flatMap { FakeWire.string($0) } + [0x0C] + FakeWire.little(UInt64(characterSet), 2)
            + FakeWire.little(UInt64(length), 4) + [type] + FakeWire.little(UInt64(flags), 2) + [decimals, 0, 0]
    }
}

/// What the client sent to log in, read as `Protocol::HandshakeResponse41` says.
struct FakeLogin: Sendable {
    var capabilities: UInt32 = 0, characterSet: UInt8 = 0
    var username = "", database: String?, plugin = "", attributes: [String: String] = [:]
    var authentication: [UInt8] = []

    init(_ payload: [UInt8]) {
        var rest = payload[...]
        func take(_ count: Int) -> [UInt8] { defer { rest = rest.dropFirst(count) }; return Array(rest.prefix(count)) }
        func number(_ count: Int) -> UInt32 { take(count).reversed().reduce(0) { $0 << 8 | UInt32($1) } }
        func text() -> String { defer { rest = rest.dropFirst() }; return String(decoding: take(rest.firstIndex(of: 0)! - rest.startIndex), as: UTF8.self) }
        capabilities = number(4)
        _ = number(4)
        characterSet = take(1)[0]
        _ = take(23)
        username = text()
        authentication = take(Int(take(1)[0]))
        if capabilities & 1 << 3 != 0 { database = text() }
        if capabilities & 1 << 19 != 0 { plugin = text() }
        if capabilities & 1 << 20 != 0 {
            _ = take(1)
            while !rest.isEmpty {
                let name = String(decoding: take(Int(take(1)[0])), as: UTF8.self)
                attributes[name] = String(decoding: take(Int(take(1)[0])), as: UTF8.self)
            }
        }
    }
}
