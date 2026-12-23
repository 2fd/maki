import DBCore
import Foundation

/// Writes commands so that the console reads the same bytes back: simple words as they are, and the rest in double quotes.
enum ConsoleText {
    static func line(_ arguments: Data...) -> String { arguments.map(argument).joined(separator: " ") }

    static func argument(_ data: Data) -> String {
        let isPlain = !data.isEmpty && data.allSatisfy { (0x21...0x7E).contains($0) && ![0x22, 0x27, 0x5C].contains($0) }
        return isPlain ? String(decoding: data, as: UTF8.self) : quoted(data)
    }

    static func quoted(_ data: Data) -> String {
        var text = "\""
        if let characters = String(validating: data, as: UTF8.self) {
            for scalar in characters.unicodeScalars {
                if scalar.isASCII { append(UInt8(scalar.value), to: &text) } else { text.unicodeScalars.append(scalar) }
            }
        } else {
            for byte in data { append(byte, to: &text) }
        }
        return text + "\""
    }

    private static func append(_ byte: UInt8, to text: inout String) {
        switch byte {
        case 0x22: text += "\\\""
        case 0x5C: text += "\\\\"
        case 0x0A: text += "\\n"
        case 0x0D: text += "\\r"
        case 0x09: text += "\\t"
        case 0x20...0x7E: text.unicodeScalars.append(Unicode.Scalar(byte))
        default: text += "\\x" + (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }
    }
}

extension KeyMutation {
    /// The one that changes. Empty when there is nothing to delete.
    var key: Data {
        switch self {
        case .setString(let key, _), .setHashField(let key, _, _), .deleteHashField(let key, _), .setTTL(let key, _), .rename(let key, _): key
        case .delete(let keys): keys.first ?? Data()
        }
    }

    /// The command that does the same in the console, for the history (QRY-4).
    func command(engine: Engine, flags: String = "0") -> String {
        func word(_ text: String) -> Data { Data(text.utf8) }
        let isRedis = engine == .redis
        switch self {
        case .setString(let key, let value):
            return isRedis ? "SET \(ConsoleText.argument(key)) \(ConsoleText.argument(value)) KEEPTTL" : "set \(ConsoleText.argument(key)) \(flags) 0 \(ConsoleText.quoted(value))"
        case .setHashField(let key, let field, let value): return ConsoleText.line(word("HSET"), key, field, value)
        case .deleteHashField(let key, let field): return ConsoleText.line(word("HDEL"), key, field)
        case .setTTL(let key, let ttl):
            guard let ttl else { return isRedis ? ConsoleText.line(word("PERSIST"), key) : ConsoleText.line(word("touch"), key, word("0")) }
            return ConsoleText.line(word(isRedis ? "EXPIRE" : "touch"), key, word(String(Int(min(max(ttl / .seconds(1), 0), 1e15)))))
        case .rename(let key, let name): return ConsoleText.line(word("RENAMENX"), key, name)
        case .delete(let keys):
            guard isRedis else { return keys.map { ConsoleText.line(word("delete"), $0) }.joined(separator: "\n") }
            return (["UNLINK"] + keys.map(ConsoleText.argument)).joined(separator: " ")
        }
    }
}

extension DBValue {
    /// The bytes of a field, a member or a value of a key.
    var keyBytes: Data? {
        switch self {
        case .bytes(let data): data
        case .text(let text), .json(let text): Data(text.utf8)
        default: nil
        }
    }
}
