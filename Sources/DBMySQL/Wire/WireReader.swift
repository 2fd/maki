import DBCore
import Foundation

/// Reads the basic types of the protocol from one packet. Every length is checked against what is left.
struct WireReader {
    private let data: Data
    private var index: Int

    init(_ data: Data) {
        self.data = data
        index = data.startIndex
    }

    var remaining: Int { data.endIndex - index }
    var isAtEnd: Bool { index == data.endIndex }

    static let malformed = DBError.protocolViolation("The server sent a malformed packet.")

    mutating func uint8() throws -> UInt8 {
        guard index < data.endIndex else { throw Self.malformed }
        defer { index += 1 }
        return data[index]
    }

    mutating func uint16() throws -> UInt16 { UInt16(truncatingIfNeeded: try integer(ofBytes: 2)) }
    mutating func uint32() throws -> UInt32 { UInt32(truncatingIfNeeded: try integer(ofBytes: 4)) }

    /// Little endian, up to 8 bytes.
    private mutating func integer(ofBytes count: Int) throws -> UInt64 {
        guard count <= remaining else { throw Self.malformed }
        var value: UInt64 = 0
        for offset in 0..<count { value |= UInt64(data[index + offset]) << UInt64(8 * offset) }
        index += count
        return value
    }

    /// `int<lenenc>`
    mutating func lengthEncodedInteger() throws -> UInt64 {
        switch try uint8() {
        case let value where value < 0xFB: UInt64(value)
        case 0xFC: try integer(ofBytes: 2)
        case 0xFD: try integer(ofBytes: 3)
        case 0xFE: try integer(ofBytes: 8)
        default: throw Self.malformed
        }
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw Self.malformed }
        defer { index += count }
        return data.subdata(in: index..<(index + count))
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, count <= remaining else { throw Self.malformed }
        index += count
    }

    /// `string<lenenc>`
    mutating func lengthEncodedBytes() throws -> Data {
        let length = try lengthEncodedInteger()
        guard length <= UInt64(remaining) else { throw Self.malformed }
        return try bytes(Int(length))
    }

    /// One field of a text row: `nil` is NULL, sent as `0xFB`.
    mutating func rowField() throws -> Data? { try rowFieldRange().map { data.subdata(in: $0) } }

    /// Where that field is in the packet.
    mutating func rowFieldRange() throws -> Range<Int>? {
        guard index < data.endIndex else { throw Self.malformed }
        guard data[index] != 0xFB else { index += 1; return nil }
        let length = try lengthEncodedInteger()
        guard length <= UInt64(remaining) else { throw Self.malformed }
        defer { index += Int(length) }
        return index..<(index + Int(length))
    }

    /// `string<NUL>`. The terminator is optional at the end of the packet: MySQL 5.5.7 to 5.5.9 leave it out.
    mutating func nulTerminatedBytes() -> Data {
        let end = data[index...].firstIndex(of: 0) ?? data.endIndex
        defer { index = min(end + 1, data.endIndex) }
        return data.subdata(in: index..<end)
    }

    /// `string<EOF>`
    mutating func rest() -> Data {
        defer { index = data.endIndex }
        return data.subdata(in: index..<data.endIndex)
    }
}

extension Data {
    mutating func append(littleEndian value: UInt32, bytes count: Int = 4) {
        for offset in 0..<count { append(UInt8(truncatingIfNeeded: value >> UInt32(8 * offset))) }
    }

    mutating func append(lengthEncoded value: Int) {
        switch value {
        case ..<0xFB: append(UInt8(value))
        case ..<0x10000: append(0xFC); append(littleEndian: UInt32(value), bytes: 2)
        case ..<0x1000000: append(0xFD); append(littleEndian: UInt32(value), bytes: 3)
        default:
            append(0xFE)
            append(littleEndian: UInt32(truncatingIfNeeded: value))
            append(littleEndian: UInt32(truncatingIfNeeded: value >> 32))
        }
    }

    mutating func append(lengthEncoded bytes: Data) {
        append(lengthEncoded: bytes.count)
        append(bytes)
    }

    mutating func append(nulTerminated text: String) {
        append(contentsOf: text.utf8)
        append(0)
    }
}
