import DBCore
import DBLanguage
import Foundation

/// `OP_MSG`, the only message that supported servers use:
/// https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/#op_msg
enum WireMessage {
    static let headerSize = 16
    /// `maxMessageSizeBytes` of every server version.
    static let maximumSize = 48_000_000
    private static let opcode: UInt32 = 2013

    private enum Flags {
        static let checksumPresent: UInt32 = 1 << 0
        static let moreToCome: UInt32 = 1 << 1
        /// Unknown flags in this half are errors.
        static let required: UInt32 = 0xFFFF
    }

    /// One command: a body section and, when there are documents, a sequence with the ones that belong to the field `name`.
    static func request(_ command: MongoDocument, id: Int32, documents: (name: String, content: RawDocuments)? = nil) throws(DBError) -> [UInt8] {
        let body = try BSONEncoder.encode(command)
        // Its size counts itself, and not the byte before it that says what kind of section it is.
        let sequenceSize = documents.map { 4 + $0.name.utf8.count + 1 + $0.content.bytes.count }
        guard let length = Int32(exactly: headerSize + 5 + body.count + (sequenceSize.map { $0 + 1 } ?? 0)), Int(length) <= maximumSize else {
            throw .syntax(message: "The command is too large for the server.", position: nil)
        }
        var message: [UInt8] = []
        message.reserveCapacity(Int(length))
        func append(_ field: Int32) { withUnsafeBytes(of: field.littleEndian) { message.append(contentsOf: $0) } }
        for field in [length, id, 0, Int32(opcode), 0] { append(field) }
        message.append(0)
        message += body
        if let documents, let sequenceSize {
            message.append(1)
            append(Int32(sequenceSize))
            message += documents.name.utf8
            message.append(0)
            message += documents.content.bytes
        }
        return message
    }

    /// Checks the header of a reply.
    /// - Returns: How many bytes follow it.
    static func payloadSize(header: Data, replyTo id: Int32) throws(DBError) -> Int {
        let bytes = [UInt8](header)[...]
        guard let length = uint32(bytes, at: 0), let responseTo = uint32(bytes, at: 8), let opcode = uint32(bytes, at: 12) else {
            throw .protocolViolation("The server sent a short message.")
        }
        guard opcode == Self.opcode else { throw .protocolViolation("The server does not speak the MongoDB protocol, or it is too old.") }
        // Flags, one section kind and an empty document.
        guard length >= headerSize + 10, length <= maximumSize else {
            throw .protocolViolation("The server sent a message of \(length) bytes; the limit is \(maximumSize).")
        }
        guard responseTo == UInt32(bitPattern: id) else { throw .protocolViolation("The server answered a different command.") }
        return Int(length) - headerSize
    }

    struct Reply: Sendable {
        var document: MongoDocument
        /// The documents of a cursor, which `document` then leaves out. Empty when nobody asked for them.
        var batch = RawDocuments()
    }

    /// The document in what follows the header.
    static func reply(payload: Data) throws(DBError) -> MongoDocument { try reply(payload: payload, separatesBatch: false).document }

    /// - Parameter separatesBatch: Hands over the documents of a cursor as they are, without decoding them.
    static func reply(payload: Data, separatesBatch: Bool) throws(DBError) -> Reply {
        var bytes = [UInt8](payload)[...]
        guard let flags = uint32(bytes, at: 0) else { throw malformed }
        guard flags & Flags.required & ~(Flags.checksumPresent | Flags.moreToCome) == 0 else {
            throw .protocolViolation("The server sent a message with unknown flags.")
        }
        // Only allowed after a request that asks for it.
        guard flags & Flags.moreToCome == 0 else { throw .protocolViolation("The server announced a reply that nobody asked for.") }
        bytes = bytes.dropFirst(4)
        if flags & Flags.checksumPresent != 0 {
            guard bytes.count >= 4 else { throw malformed }
            bytes = bytes.dropLast(4)
        }

        var reply: Reply?
        var sequences: [(name: String, documents: [MongoValue])] = []
        while let kind = bytes.popFirst() {
            guard let size = uint32(bytes, at: 0).map(Int.init), size >= 5, size <= bytes.count else { throw malformed }
            let section = bytes.prefix(size)
            bytes = bytes.dropFirst(size)
            switch kind {
            case 0:
                guard reply == nil else { throw malformed }
                reply = try self.reply(body: section, separatesBatch)
            case 1: sequences.append(try sequence(section.dropFirst(4)))
            default: throw malformed
            }
        }
        guard var reply else { throw malformed }
        for (name, documents) in sequences {
            guard reply.document[name] == nil else { throw malformed }
            reply.document[name] = .array(documents)
        }
        return reply
    }

    /// Text that is not UTF-8 is only tolerated in errors: repairing data would corrupt it when it is saved again.
    private static func reply(body bytes: ArraySlice<UInt8>, _ separatesBatch: Bool) throws(DBError) -> Reply {
        do {
            return separatesBatch ? try BSONDecoder.cursorReply(bytes) : Reply(document: try BSONDecoder.document(bytes))
        } catch {
            guard let repaired = try? BSONDecoder.document(bytes, repairsText: true),
                  ServerFailure.isFailure(repaired) || repaired["writeErrors"] != nil else { throw error }
            return Reply(document: repaired)
        }
    }

    /// An identifier and documents one after the other.
    private static func sequence(_ bytes: ArraySlice<UInt8>) throws(DBError) -> (name: String, documents: [MongoValue]) {
        guard let end = bytes.firstIndex(of: 0), let name = String(validating: bytes[..<end], as: UTF8.self) else { throw malformed }
        var rest = bytes[(end + 1)...], documents: [MongoValue] = []
        while !rest.isEmpty {
            guard let size = uint32(rest, at: 0).map(Int.init), size >= 5, size <= rest.count else { throw malformed }
            documents.append(.document(try BSONDecoder.document(rest.prefix(size))))
            rest = rest.dropFirst(size)
        }
        return (name, documents)
    }

    private static func uint32(_ bytes: ArraySlice<UInt8>, at offset: Int) -> UInt32? {
        guard bytes.count >= offset + 4 else { return nil }
        return bytes.dropFirst(offset).prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static let malformed = DBError.protocolViolation("The server sent a malformed message.")
}
