import DBCore
import Foundation

/// Cuts what arrives from the server into messages: a type byte, a length that includes itself, and a body.
struct FrameBuffer {
    typealias Frame = (type: UInt8, body: ArraySlice<UInt8>)

    /// PostgreSQL itself limits a row to 1 GB; a grid cannot use one that comes close.
    static let maximumRow = 256 << 20
    static let maximumOther = 16 << 20
    private static let headerSize = 5
    private static let keptCapacity = 4 << 20

    private var bytes: [UInt8] = []
    private var head = 0

    /// Frames taken before are invalid from here on: keeping one makes this call copy the buffer.
    mutating func append(_ data: Data) {
        if head == bytes.count {
            bytes.removeAll(keepingCapacity: bytes.capacity <= Self.keptCapacity)
        } else if head > 0 {
            bytes.removeFirst(head)
        }
        head = 0
        bytes.append(contentsOf: data)
    }

    /// Gives away what arrived and nobody took.
    mutating func takeRest() -> Data {
        defer { (bytes, head) = ([], 0) }
        return Data(bytes[head...])
    }

    /// `nil` when the next message is not complete.
    mutating func next() throws(DBError) -> Frame? {
        guard bytes.count - head >= Self.headerSize else { return nil }
        let type = bytes[head]
        let declared = bytes[(head + 1)..<(head + Self.headerSize)].reduce(0) { $0 << 8 | Int($1) }
        let length = declared - 4
        let limit = type == UInt8(ascii: "D") || type == UInt8(ascii: "d") ? Self.maximumRow : Self.maximumOther
        guard length >= 0 else { throw ByteReader.malformed }
        guard length <= limit else {
            throw .protocolViolation("The server sent a message of \(length) bytes; the limit is \(limit).")
        }
        let start = head + Self.headerSize
        guard bytes.count - start >= length else { return nil }
        head = start + length
        return (type, bytes[start..<head])
    }
}
