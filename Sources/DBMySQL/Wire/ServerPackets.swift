import DBCore
import Foundation

struct ErrorPacket {
    static let header: UInt8 = 0xFF
    let serverError: ServerError

    init(_ payload: Data) throws {
        var reader = WireReader(payload)
        guard try reader.uint8() == Self.header else { throw WireReader.malformed }
        let code = try reader.uint16()
        var message = reader.rest()
        // `#` and five characters of SQLSTATE. Errors sent before the handshake do not have it.
        if message.first == UInt8(ascii: "#"), message.count >= 6 { message = message.dropFirst(6) }
        let text = String(decoding: message.prefix(8192), as: UTF8.self)
        serverError = ServerError(message: text.isEmpty ? "The server reported error \(code)." : text, code: String(code))
    }
}

/// How a command or a result set ended.
struct CompletionPacket {
    var affectedRows: UInt64 = 0
    let status: ServerStatus
    let warningCount: Int
    /// For example `Rows matched: 1  Changed: 0  Warnings: 0`.
    var info: String?

    /// An OK packet, with header `0x00`, or `0xFE` after the rows of a result set.
    init(ok payload: Data) throws {
        var reader = WireReader(payload)
        try reader.skip(1)
        affectedRows = try reader.lengthEncodedInteger()
        _ = try reader.lengthEncodedInteger() // last insert id
        status = ServerStatus(rawValue: try reader.uint16())
        warningCount = Int(try reader.uint16())
        let rest = reader.rest()
        guard !rest.isEmpty else { return }
        // Documented as text up to the end of the packet, but servers write its length first.
        var prefixed = WireReader(rest)
        if let text = try? prefixed.lengthEncodedBytes(), prefixed.isAtEnd {
            info = text.isEmpty ? nil : String(decoding: text, as: UTF8.self)
        } else {
            info = String(decoding: rest, as: UTF8.self)
        }
    }

    init(eof payload: Data) throws {
        var reader = WireReader(payload)
        try reader.skip(1)
        warningCount = Int(try reader.uint16())
        status = ServerStatus(rawValue: try reader.uint16())
    }

    /// The packet that ends the rows, or `nil` for a row. A row may also start with `0xFE`, the mark of a length of 8 bytes,
    /// but only when it is longer than any of these packets.
    init?(endOfRows payload: Data, capabilities: Capabilities) throws {
        guard payload.first == 0xFE else { return nil }
        if payload.count <= 5 {
            try self.init(eof: payload)
        } else if capabilities.contains(.deprecateEOF), payload.count < PacketChannel.maximumPartLength {
            try self.init(ok: payload)
        } else {
            return nil
        }
    }
}

/// `Protocol::ColumnDefinition41`
struct ColumnDefinition {
    var name: String
    var characterSet: UInt16
    /// Largest size in bytes; bits for BIT, digits and signs for numbers.
    var length: UInt32
    var type: UInt8
    var flags: UInt16
    var decimals: UInt8

    init(_ payload: Data) throws {
        var reader = WireReader(payload)
        // catalog, schema, table, org_table
        for _ in 0..<4 { _ = try reader.lengthEncodedBytes() }
        name = String(decoding: try reader.lengthEncodedBytes(), as: UTF8.self)
        _ = try reader.lengthEncodedBytes() // org_name
        guard try reader.lengthEncodedInteger() >= 12 else { throw WireReader.malformed }
        characterSet = try reader.uint16()
        length = try reader.uint32()
        type = try reader.uint8()
        flags = try reader.uint16()
        decimals = try reader.uint8()
    }
}
