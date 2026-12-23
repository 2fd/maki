import DBCore
import Foundation

/// Follows the messages of the server while their bytes pass on to somebody else. It only reads the ones that say how things are going.
struct MessageScanner {
    private static let headerSize = 5
    /// Of one of the messages that it reads. No server writes longer ones.
    private static let maximumRead = 1 << 20
    /// Error, completion, ready for the next request, parameter, start of a `COPY … FROM STDIN`.
    private static let relevant = Set("ECZSG".utf8)

    private var header: [UInt8] = []
    /// What is left of the body of the current message.
    private var rest = 0
    private var body: [UInt8]?

    /// Whether the last byte was the last one of a message.
    var isBetweenMessages: Bool { header.isEmpty && rest == 0 }

    mutating func scan(_ data: Data, _ found: (BackendMessage) -> Void) throws(DBError) {
        var bytes = data[...]
        while !bytes.isEmpty {
            if header.count < Self.headerSize {
                let part = bytes.prefix(Self.headerSize - header.count)
                header += part
                bytes = bytes.dropFirst(part.count)
                guard header.count == Self.headerSize else { return }
                rest = header.dropFirst().reduce(0) { $0 << 8 | Int($1) } - 4
                guard rest >= 0 else { throw ByteReader.malformed }
                body = Self.relevant.contains(header[0]) && rest <= Self.maximumRead ? [] : nil
            }
            let part = bytes.prefix(rest)
            body?.append(contentsOf: part)
            rest -= part.count
            bytes = bytes.dropFirst(part.count)
            guard rest == 0 else { return }
            if let body { found(try BackendMessage(type: header[0], body: body[...])) }
            header.removeAll(keepingCapacity: true)
            body = nil
        }
    }
}
