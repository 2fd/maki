import DBCore
import Foundation

/// Reads the fields of one message. The bytes come from the network, so every read is checked against the end of the message.
struct ByteReader {
    private var bytes: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes }

    static let malformed = DBError.protocolViolation("The server sent a malformed message.")

    mutating func byte() throws(DBError) -> UInt8 {
        guard let byte = bytes.popFirst() else { throw Self.malformed }
        return byte
    }

    mutating func int16() throws(DBError) -> Int16 { Int16(bitPattern: try unsigned(2)) }
    mutating func int32() throws(DBError) -> Int32 { Int32(bitPattern: try unsigned(4)) }
    mutating func oid() throws(DBError) -> UInt32 { try unsigned(4) }

    /// How many fields follow. Negative counts are not valid anywhere in the protocol.
    mutating func count() throws(DBError) -> Int {
        let count = Int(try int16())
        guard count >= 0 else { throw Self.malformed }
        return count
    }

    mutating func bytes(_ count: Int) throws(DBError) -> ArraySlice<UInt8> {
        guard count >= 0, count <= bytes.count else { throw Self.malformed }
        let end = bytes.startIndex + count
        defer { bytes = bytes[end...] }
        return bytes[..<end]
    }

    /// A string ended by a zero byte.
    mutating func string() throws(DBError) -> String {
        guard let end = bytes.firstIndex(of: 0) else { throw Self.malformed }
        defer { bytes = bytes[(end + 1)...] }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    mutating func rest() -> ArraySlice<UInt8> {
        defer { bytes = [] }
        return bytes
    }

    func finish() throws(DBError) {
        guard bytes.isEmpty else { throw Self.malformed }
    }

    private mutating func unsigned<Value: FixedWidthInteger & UnsignedInteger>(_ size: Int) throws(DBError) -> Value {
        try bytes(size).reduce(0) { $0 << 8 | Value(truncatingIfNeeded: $1) }
    }
}
