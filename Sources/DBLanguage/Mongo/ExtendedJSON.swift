import DBCore
import Foundation

/// MongoDB Extended JSON v2.
public enum ExtendedJSONStyle: Sendable, Hashable {
    /// Every type is explicit: `{"$numberInt":"5"}`.
    case canonical
    /// Readable, as the specification defines it. An `int64` that fits in 32 bits comes back as `int32`.
    case relaxed
    /// `relaxed`, except that values which would come back with another type are canonical. For text the user edits (DOC-3).
    case editable
}

extension MongoValue {
    public func extendedJSON(_ style: ExtendedJSONStyle = .relaxed, pretty: Bool = false) -> String {
        var writer = ExtendedJSONWriter(style: style, isPretty: pretty)
        writer.write(self)
        return writer.output
    }

    /// Reads Extended JSON v2 in any style, and the relaxed literals of the query parser (unquoted keys, `ObjectId("…")`).
    /// - Throws: `DBError.syntax` with a UTF-16 position.
    public init(extendedJSON text: String) throws {
        var parser = try MongoLiteralParser(text)
        self = try parser.wholeValue()
    }
}

extension MongoDocument {
    public func extendedJSON(_ style: ExtendedJSONStyle = .relaxed, pretty: Bool = false) -> String {
        MongoValue.document(self).extendedJSON(style, pretty: pretty)
    }

    public init(extendedJSON text: String) throws {
        guard case .document(let document) = try MongoValue(extendedJSON: text) else {
            throw DBError.syntax(message: "Expected a document.", position: 0)
        }
        self = document
    }
}

private struct ExtendedJSONWriter {
    /// A document or array being written. They live in an array so that deep values from a server cannot exhaust the stack.
    private struct Container {
        var fields: [MongoDocument.Field] = []
        var elements: [MongoValue] = []
        var isDocument: Bool
        var next = 0
        var count: Int { isDocument ? fields.count : elements.count }
    }

    let style: ExtendedJSONStyle
    let isPretty: Bool
    private(set) var output = ""

    init(style: ExtendedJSONStyle, isPretty: Bool) {
        self.style = style
        self.isPretty = isPretty
    }

    mutating func write(_ root: MongoValue) {
        var open: [Container] = []
        var pending: MongoValue? = root
        while true {
            if let value = pending {
                pending = nil
                switch value {
                case .document(let document): open.append(Container(fields: document.fields, isDocument: true))
                case .array(let elements): open.append(Container(elements: elements, isDocument: false))
                case .javascriptWithScope(let code, let scope):
                    open.append(Container(fields: [.init(key: "$code", value: .string(code)), .init(key: "$scope", value: .document(scope))], isDocument: true))
                default: writeScalar(value)
                }
                if let container = open.last, container.next == 0 { output += container.isDocument ? "{" : "[" }
            }
            guard var container = open.popLast() else { return }
            guard container.next < container.count else {
                if container.count > 0 { breakLine(open.count) }
                output += container.isDocument ? "}" : "]"
                if open.isEmpty { return }
                continue
            }
            if container.next > 0 { output += "," }
            breakLine(open.count + 1)
            if container.isDocument {
                writeString(container.fields[container.next].key)
                output += isPretty ? ": " : ":"
                pending = container.fields[container.next].value
            } else {
                pending = container.elements[container.next]
            }
            container.next += 1
            open.append(container)
        }
    }

    private mutating func breakLine(_ depth: Int) {
        if isPretty { output += "\n" + String(repeating: "  ", count: depth) }
    }

    /// Type wrappers stay on one line even when the document around them does not.
    private mutating func writeScalar(_ value: MongoValue) {
        switch value {
        case .double(let number):
            if style == .canonical || !number.isFinite { wrap("$numberDouble", Self.text(of: number)) } else { output += Self.text(of: number) }
        case .string(let text): writeString(text)
        case .binary(let data, let subtype):
            let hex = String(subtype, radix: 16)
            output += #"{"$binary":{"base64":"\#(data.base64EncodedString())","subType":"\#(hex.count == 1 ? "0" + hex : hex)"}}"#
        case .objectID(let id): wrap("$oid", id.description)
        case .bool(let flag): output += flag ? "true" : "false"
        case .date(let milliseconds):
            if style != .canonical, let text = MongoDate.isoText(milliseconds: milliseconds) {
                wrap("$date", text)
            } else {
                output += #"{"$date":{"$numberLong":"\#(milliseconds)"}}"#
            }
        case .regex(let pattern, let options):
            output += #"{"$regularExpression":{"pattern":"#
            writeString(pattern)
            output += #","options":"#
            writeString(options)
            output += "}}"
        case .javascript(let code): wrap("$code", code)
        case .int32(let number):
            if style == .canonical { wrap("$numberInt", String(number)) } else { output += String(number) }
        case .timestamp(let seconds, let increment): output += #"{"$timestamp":{"t":\#(seconds),"i":\#(increment)}}"#
        case .int64(let number):
            let comesBackAsInt32 = Int32(exactly: number) != nil
            if style == .canonical || (style == .editable && comesBackAsInt32) {
                wrap("$numberLong", String(number))
            } else {
                output += String(number)
            }
        case .decimal128(let number): wrap("$numberDecimal", number.description)
        case .minKey: output += #"{"$minKey":1}"#
        case .maxKey: output += #"{"$maxKey":1}"#
        case .undefined: output += #"{"$undefined":true}"#
        case .dbPointer(let namespace, let id):
            output += #"{"$dbPointer":{"$ref":"#
            writeString(namespace)
            output += #","$id":{"$oid":"\#(id)"}}}"#
        case .symbol(let text): wrap("$symbol", text)
        case .null, .document, .array, .javascriptWithScope: output += "null"
        }
    }

    private static func text(of number: Double) -> String {
        if number.isNaN { return "NaN" }
        if number.isInfinite { return number < 0 ? "-Infinity" : "Infinity" }
        return number.description
    }

    private mutating func wrap(_ key: String, _ text: String) {
        output += isPretty ? "{ \"\(key)\": " : "{\"\(key)\":"
        writeString(text)
        output += isPretty ? " }" : "}"
    }

    private mutating func writeString(_ text: String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{8}": output += "\\b"
            case "\u{C}": output += "\\f"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}
