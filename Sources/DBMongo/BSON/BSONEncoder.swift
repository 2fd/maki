import DBCore
import DBLanguage
import Foundation

/// Writes BSON 1.1 (bsonspec.org).
struct BSONEncoder {
    /// The server accepts 200 levels in a command, and stores 100.
    private static let maximumDepth = 200

    /// A document or array being written. They live in an array so that nested values cannot exhaust the stack.
    private struct Container {
        enum Content { case fields([MongoDocument.Field]), elements([MongoValue]) }
        let content: Content
        /// Where its length goes, and the one of the code value around a scope.
        let start: Int
        var codeStart: Int?
        var next = 0

        var count: Int {
            switch content {
            case .fields(let fields): fields.count
            case .elements(let elements): elements.count
            }
        }
    }

    private var output: [UInt8] = []

    static func encode(_ document: MongoDocument) throws(DBError) -> [UInt8] {
        var encoder = BSONEncoder()
        try encoder.write(document)
        return encoder.output
    }

    private mutating func write(_ document: MongoDocument) throws(DBError) {
        var open = [begin(.fields(document.fields))]
        while var container = open.popLast() {
            guard container.next < container.count else {
                output.append(0)
                try patchLength(at: container.start)
                if let codeStart = container.codeStart { try patchLength(at: codeStart) }
                continue
            }
            let key: String, value: MongoValue
            switch container.content {
            case .fields(let fields): (key, value) = (fields[container.next].key, fields[container.next].value)
            case .elements(let elements): (key, value) = (String(container.next), elements[container.next])
            }
            container.next += 1
            open.append(container)

            output.append(value.bsonType)
            try writeCString(key, "A field name")
            guard let child = child(value) else {
                try writeScalar(value)
                continue
            }
            guard open.count < Self.maximumDepth else { throw Self.invalid("The document has too many nested levels.") }
            open.append(child)
        }
    }

    // MARK: Containers

    private mutating func child(_ value: MongoValue) -> Container? {
        switch value {
        case .document(let document): return begin(.fields(document.fields))
        case .array(let elements): return begin(.elements(elements))
        case .javascriptWithScope(let code, let scope):
            let codeStart = output.count
            append(Int32(0))
            writeString(code)
            var container = begin(.fields(scope.fields))
            container.codeStart = codeStart
            return container
        default: return nil
        }
    }

    private mutating func begin(_ content: Container.Content) -> Container {
        let start = output.count
        append(Int32(0))
        return Container(content: content, start: start)
    }

    private mutating func patchLength(at start: Int) throws(DBError) {
        guard let length = Int32(exactly: output.count - start) else { throw Self.invalid("The document is too large.") }
        withUnsafeBytes(of: length.littleEndian) { output.replaceSubrange(start..<start + 4, with: $0) }
    }

    // MARK: Scalars

    private mutating func writeScalar(_ value: MongoValue) throws(DBError) {
        switch value {
        case .double(let number): append(number.bitPattern)
        case .string(let text), .javascript(let text), .symbol(let text): writeString(text)
        case .binary(let data, let subtype):
            append(Int32(clamping: subtype == 2 ? data.count + 4 : data.count))
            output.append(subtype)
            // The old generic subtype repeats the length inside.
            if subtype == 2 { append(Int32(clamping: data.count)) }
            output.append(contentsOf: data)
        case .objectID(let id): output.append(contentsOf: id.bytes)
        case .bool(let flag): output.append(flag ? 1 : 0)
        case .date(let milliseconds): append(milliseconds)
        case .regex(let pattern, let options):
            try writeCString(pattern, "A regular expression")
            // The specification stores options in alphabetical order.
            try writeCString(String(options.sorted()), "A regular expression")
        case .int32(let number): append(number)
        case .timestamp(let seconds, let increment):
            append(increment)
            append(seconds)
        case .int64(let number): append(number)
        case .decimal128(let number): output.append(contentsOf: number.bytes)
        case .dbPointer(let namespace, let id):
            writeString(namespace)
            output.append(contentsOf: id.bytes)
        case .null, .undefined, .minKey, .maxKey: break
        case .document, .array, .javascriptWithScope: throw Self.invalid("The document could not be encoded.")
        }
    }

    private mutating func writeString(_ text: String) {
        append(Int32(clamping: text.utf8.count + 1))
        output.append(contentsOf: text.utf8)
        output.append(0)
    }

    /// The text ends at the first zero: what follows would be read as something else.
    private mutating func writeCString(_ text: String, _ what: String) throws(DBError) {
        guard !text.utf8.contains(0) else { throw Self.invalid("\(what) cannot contain a null character.") }
        output.append(contentsOf: text.utf8)
        output.append(0)
    }

    private mutating func append(_ number: some FixedWidthInteger) {
        withUnsafeBytes(of: number.littleEndian) { output.append(contentsOf: $0) }
    }

    private static func invalid(_ message: String) -> DBError { .syntax(message: message, position: nil) }
}

private extension MongoValue {
    var bsonType: UInt8 {
        switch self {
        case .double: 0x01
        case .string: 0x02
        case .document: 0x03
        case .array: 0x04
        case .binary: 0x05
        case .undefined: 0x06
        case .objectID: 0x07
        case .bool: 0x08
        case .date: 0x09
        case .null: 0x0A
        case .regex: 0x0B
        case .dbPointer: 0x0C
        case .javascript: 0x0D
        case .symbol: 0x0E
        case .javascriptWithScope: 0x0F
        case .int32: 0x10
        case .timestamp: 0x11
        case .int64: 0x12
        case .decimal128: 0x13
        case .maxKey: 0x7F
        case .minKey: 0xFF
        }
    }
}
