import DBCore
import DBLanguage
import Foundation

/// Reads BSON 1.1 (bsonspec.org) that comes from a server. Every length is checked against what contains it.
struct BSONDecoder {
    /// Servers nest at most 200 levels.
    private static let maximumDepth = 250
    /// A value takes far more memory than its shortest encoding (2 bytes), so a small message could ask for gigabytes.
    /// Real messages stay well below: 48 MB of 32-bit integers in arrays is about 5 million.
    private static let maximumValues = 8_000_000

    /// A document or array being read. They live in an array so that nested data cannot exhaust the stack.
    private struct Container {
        enum Kind { case document, array, scope(code: String) }
        let kind: Kind
        /// Name of the container in its parent.
        let key: String
        /// Index of the final zero byte.
        let terminator: Int
        var fields: [MongoDocument.Field] = []
        var elements: [MongoValue] = []

        mutating func append(_ value: MongoValue, key: String) {
            if case .array = kind { elements.append(value) } else { fields.append(.init(key: key, value: value)) }
        }

        var value: MongoValue {
            switch kind {
            case .document: .document(MongoDocument(fields))
            case .array: .array(elements)
            case .scope(let code): .javascriptWithScope(code, scope: MongoDocument(fields))
            }
        }
    }

    private let bytes: ArraySlice<UInt8>
    private let repairsText: Bool
    private var position: Int
    /// End of the readable part of the current container.
    private var limit: Int
    /// The batch of a cursor, when it is wanted apart.
    private var batch: RawDocuments?

    /// Reads one document that takes all the bytes.
    /// - Parameter repairsText: Replaces invalid UTF-8 instead of failing. Servers cut long error messages in the middle of a character.
    static func document(_ bytes: ArraySlice<UInt8>, repairsText: Bool = false) throws(DBError) -> MongoDocument {
        var decoder = BSONDecoder(bytes: bytes, repairsText: repairsText, position: bytes.startIndex, limit: bytes.endIndex)
        return try decoder.wholeDocument()
    }

    /// Reads the reply of a cursor and leaves the documents of its batch as they are.
    static func cursorReply(_ bytes: ArraySlice<UInt8>) throws(DBError) -> WireMessage.Reply {
        var decoder = BSONDecoder(bytes: bytes, repairsText: false, position: bytes.startIndex, limit: bytes.endIndex, batch: RawDocuments())
        let document = try decoder.wholeDocument()
        return WireMessage.Reply(document: document, batch: decoder.batch ?? RawDocuments())
    }

    private mutating func wholeDocument() throws(DBError) -> MongoDocument {
        var open = [try container(.document, key: "", endingAt: bytes.endIndex)]
        var values = 0
        while var current = open.popLast() {
            limit = current.terminator
            guard position < limit else {
                guard bytes[position] == 0 else { throw Self.malformed("a document without its end mark") }
                position += 1
                guard var parent = open.popLast() else { return MongoDocument(current.fields) }
                parent.append(current.value, key: current.key)
                open.append(parent)
                continue
            }
            values += 1
            guard values <= Self.maximumValues else { throw .protocolViolation("The server sent too many values in one message.") }
            let type = bytes[position]
            position += 1
            let key = try cString()
            if batch != nil, type == 0x04, open.count == 1, current.key == "cursor", key == "firstBatch" || key == "nextBatch" {
                try takeBatch()
                open.append(current)
            } else if let child = try child(type, key: key) {
                guard open.count + 1 < Self.maximumDepth else { throw Self.malformed("too many nested levels") }
                open.append(current)
                open.append(child)
            } else {
                current.append(try scalar(type), key: key)
                open.append(current)
            }
        }
        throw Self.malformed("no document")
    }

    // MARK: Containers

    private mutating func child(_ type: UInt8, key: String) throws(DBError) -> Container? {
        switch type {
        case 0x03: return try container(.document, key: key)
        case 0x04: return try container(.array, key: key)
        case 0x0F:
            let start = position
            let length = Int(try int32())
            guard length >= 14, length <= limit - start else { throw Self.malformed("a wrong length of code") }
            return try container(.scope(code: try string()), key: key, endingAt: start + length)
        default: return nil
        }
    }

    /// - Parameter end: Where the container must end, when something else already says it.
    private mutating func container(_ kind: Container.Kind, key: String, endingAt end: Int? = nil) throws(DBError) -> Container {
        let start = position
        let length = Int(try int32())
        guard length >= 5, length <= limit - start, end == nil || end == start + length else {
            throw Self.malformed("a wrong length of document")
        }
        return Container(kind: kind, key: key, terminator: start + length - 1)
    }

    /// An array of documents. Only the length and the end mark of each one are checked.
    private mutating func takeBatch() throws(DBError) {
        let start = position, length = Int(try int32())
        guard length >= RawDocuments.minimumSize, length <= limit - start, bytes[start + length - 1] == 0 else {
            throw Self.malformed("a wrong length of document")
        }
        batch?.reserveCapacity(length)
        limit = start + length - 1
        while position < limit {
            guard bytes[position] == 0x03 else { throw Self.malformed("a batch with something else than documents") }
            position += 1
            guard let end = bytes[position..<limit].firstIndex(of: 0) else { throw Self.malformed("a name without its end mark") }
            position = end + 1
            guard limit - position >= RawDocuments.minimumSize else { throw Self.malformed("a wrong length of document") }
            let size = RawDocuments.length(bytes[position...])
            guard size >= RawDocuments.minimumSize, size <= limit - position, bytes[position + size - 1] == 0 else {
                throw Self.malformed("a wrong length of document")
            }
            batch?.append(bytes[position..<position + size])
            position += size
        }
        position += 1
    }

    // MARK: Scalars

    private mutating func scalar(_ type: UInt8) throws(DBError) -> MongoValue {
        switch type {
        case 0x01: return .double(Double(bitPattern: try uint64()))
        case 0x02: return .string(try string())
        case 0x05: return try binary()
        case 0x06: return .undefined
        case 0x07: return .objectID(try objectID())
        case 0x08:
            switch try take(1).first {
            case 0: return .bool(false)
            case 1: return .bool(true)
            default: throw Self.malformed("a wrong boolean")
            }
        case 0x09: return .date(milliseconds: Int64(bitPattern: try uint64()))
        case 0x0A: return .null
        case 0x0B:
            let pattern = try cString()
            return .regex(pattern: pattern, options: try cString())
        case 0x0C:
            let namespace = try string()
            return .dbPointer(namespace: namespace, id: try objectID())
        case 0x0D: return .javascript(try string())
        case 0x0E: return .symbol(try string())
        case 0x10: return .int32(try int32())
        case 0x11:
            let increment = UInt32(bitPattern: try int32())
            return .timestamp(seconds: UInt32(bitPattern: try int32()), increment: increment)
        case 0x12: return .int64(Int64(bitPattern: try uint64()))
        case 0x13:
            guard let number = MongoDecimal128(bytes: Data(try take(16))) else { throw Self.malformed("a wrong decimal") }
            return .decimal128(number)
        case 0x7F: return .maxKey
        case 0xFF: return .minKey
        default: throw Self.malformed("an unknown type")
        }
    }

    private mutating func binary() throws(DBError) -> MongoValue {
        let length = Int(try int32())
        guard length >= 0, let subtype = try take(1).first else { throw Self.malformed("a wrong length of binary data") }
        guard subtype == 2 else { return .binary(Data(try take(length)), subtype: subtype) }
        // The old generic subtype repeats the length inside.
        guard length >= 4, Int(try int32()) == length - 4 else { throw Self.malformed("a wrong length of binary data") }
        return .binary(Data(try take(length - 4)), subtype: subtype)
    }

    private mutating func objectID() throws(DBError) -> MongoObjectID {
        guard let id = MongoObjectID(bytes: Data(try take(12))) else { throw Self.malformed("a wrong ObjectId") }
        return id
    }

    /// Text with its length, which includes a final zero.
    private mutating func string() throws(DBError) -> String {
        let length = Int(try int32())
        guard length >= 1 else { throw Self.malformed("a wrong length of text") }
        let content = try take(length)
        guard content.last == 0 else { throw Self.malformed("text without its end mark") }
        return try text(content.dropLast())
    }

    private mutating func cString() throws(DBError) -> String {
        guard let end = bytes[position..<limit].firstIndex(of: 0) else { throw Self.malformed("a name without its end mark") }
        defer { position = end + 1 }
        return try text(bytes[position..<end])
    }

    private func text(_ content: ArraySlice<UInt8>) throws(DBError) -> String {
        if let text = String(validating: content, as: UTF8.self) { return text }
        guard repairsText else { throw Self.malformed("text that is not valid UTF-8") }
        return String(decoding: content, as: UTF8.self)
    }

    private mutating func int32() throws(DBError) -> Int32 {
        Int32(bitPattern: try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) })
    }

    private mutating func uint64() throws(DBError) -> UInt64 {
        try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    private mutating func take(_ count: Int) throws(DBError) -> ArraySlice<UInt8> {
        guard count >= 0, count <= limit - position else { throw Self.malformed("a value longer than its document") }
        defer { position += count }
        return bytes[position..<position + count]
    }

    private static func malformed(_ what: String) -> DBError { .protocolViolation("The server sent malformed BSON: \(what).") }
}
