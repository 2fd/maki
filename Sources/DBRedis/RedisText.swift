import DBCore
import Foundation

/// Bytes that Redis does not describe, shown as text. Keys, fields and values may hold anything.
enum RedisText {
    /// UTF-8 as is; any other byte as `\xNN`.
    static func readable(_ data: Data) -> String {
        if let text = String(validating: data, as: UTF8.self) { return text }
        let bytes = Array(data)
        var result = ""
        var index = 0
        while index < bytes.count {
            let length = switch bytes[index] {
            case 0xC2...0xDF: 2
            case 0xE0...0xEF: 3
            case 0xF0...0xF4: 4
            default: 1
            }
            if index + length <= bytes.count, let scalar = String(validating: bytes[index..<index + length], as: UTF8.self) {
                result += scalar
                index += length
            } else {
                result += "\\x" + hex(bytes[index])
                index += 1
            }
        }
        return result
    }

    /// Text when the bytes are UTF-8 without NUL, which no text has; otherwise the bytes.
    static func cell(_ data: Data) -> DBValue {
        guard !data.contains(0), let text = String(validating: data, as: UTF8.self) else { return .bytes(data) }
        return .text(text)
    }

    static func json(_ value: RESPValue) -> String {
        var output = ""
        write(value, to: &output)
        return output
    }

    /// An object, or an array of pairs when a field is repeated (streams allow it).
    static func json(pairs: [(first: RESPValue, second: RESPValue)]) -> String {
        var output = ""
        write(pairs, to: &output)
        return output
    }

    /// The parser caps the depth of a reply, so this recursion is bounded.
    private static func write(_ value: RESPValue, to output: inout String) {
        switch value {
        case .null: output += "null"
        case .bool(let value): output += value ? "true" : "false"
        case .integer(let value): output += String(value)
        case .double(let text), .bigNumber(let text):
            if isJSONNumber(text) { output += text } else { quote(text, to: &output) }
        case .status(let text): quote(text, to: &output)
        case .string(let data): quote(readable(data), to: &output)
        case .error(let error): quote(error.inlineText, to: &output)
        case .list(let items): write(items, to: &output)
        case .map: write(value.pairs ?? [], to: &output)
        }
    }

    private static func write(_ items: [RESPValue], to output: inout String) {
        output += "["
        for (index, item) in items.enumerated() {
            if index > 0 { output += "," }
            write(item, to: &output)
        }
        output += "]"
    }

    private static func write(_ pairs: [(first: RESPValue, second: RESPValue)], to output: inout String) {
        let names = pairs.map { name(of: $0.first) }
        guard Set(names).count == names.count else { return write(pairs.map { .list([$0.first, $0.second]) }, to: &output) }
        output += "{"
        for (index, pair) in pairs.enumerated() {
            if index > 0 { output += "," }
            quote(names[index], to: &output)
            output += ":"
            write(pair.second, to: &output)
        }
        output += "}"
    }

    private static func name(of key: RESPValue) -> String {
        if let text = key.text { return text }
        return switch key {
        case .double(let text), .bigNumber(let text): text
        default: json(key)
        }
    }

    /// JSON has no `inf`, `nan`, leading plus or bare dot.
    private static func isJSONNumber(_ text: String) -> Bool {
        text.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil
    }

    private static func hex(_ byte: UInt8) -> String { (byte < 0x10 ? "0" : "") + String(byte, radix: 16) }

    private static func quote(_ text: String, to output: inout String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\0"..."\u{1F}", "\u{7F}"..."\u{9F}": output += "\\u00" + hex(UInt8(truncatingIfNeeded: scalar.value))
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}
