import DBCore
import Foundation

/// A complete reply, in the terms that RESP2 and RESP3 share.
enum RESPValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    /// Text as the server printed it.
    case double(String)
    case bigNumber(String)
    case status(String)
    case string(Data)
    case error(RedisError)
    /// Arrays and sets.
    case list([RESPValue])
    /// Keys and values alternate, as RESP2 sends them.
    case map([RESPValue])

    var integer: Int64? {
        switch self {
        case .integer(let value): value
        case .string(let data): Int64(String(decoding: data, as: UTF8.self))
        default: nil
        }
    }

    /// Text of a status or a string.
    var text: String? {
        switch self {
        case .status(let text): text
        case .string(let data): RedisText.readable(data)
        default: nil
        }
    }

    /// Bytes of a string or a status, which some servers send for short ones.
    var bytes: Data? {
        switch self {
        case .string(let data): data
        case .status(let text): Data(text.utf8)
        default: nil
        }
    }

    /// Elements of an array or set, and keys and values of a map one after the other.
    var elements: [RESPValue]? {
        switch self {
        case .list(let items), .map(let items): items
        default: nil
        }
    }

    /// Field and value pairs: a map, a flat RESP2 array, or an array of pairs. `nil` when the reply has another shape.
    var pairs: [(first: RESPValue, second: RESPValue)]? {
        guard let items = elements else { return nil }
        if case .list = self, let nested = Self.nestedPairs(items) { return nested }
        guard items.count.isMultiple(of: 2) else { return nil }
        return stride(from: 0, to: items.count, by: 2).map { (items[$0], items[$0 + 1]) }
    }

    private static func nestedPairs(_ items: [RESPValue]) -> [(first: RESPValue, second: RESPValue)]? {
        guard !items.isEmpty else { return nil }
        var pairs: [(first: RESPValue, second: RESPValue)] = []
        pairs.reserveCapacity(items.count)
        for item in items {
            guard case .list(let pair) = item, pair.count == 2 else { return nil }
            pairs.append((pair[0], pair[1]))
        }
        return pairs
    }
}

/// An error reply: `-WRONGTYPE Operation against a key…`.
struct RedisError: Sendable, Hashable {
    /// The uppercase word that starts the reply, by convention.
    let code: String?
    let message: String

    private static let maximumLength = 2000

    init(_ bytes: Data) {
        var text = String(decoding: bytes.prefix(Self.maximumLength), as: UTF8.self)
        // Servers quote the arguments of a command they do not know, and those may be credentials (CON-9).
        if let echo = text.range(of: "with args beginning with", options: .caseInsensitive) {
            text = String(text[..<echo.lowerBound])
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ", \r\n"))
        let word = text.prefix { !$0.isWhitespace }
        let isCode = word.count > 1 && word.utf8.allSatisfy { (0x41...0x5A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F }
        code = isCode ? String(word) : nil
        let rest = text.dropFirst(isCode ? word.count : 0).trimmingCharacters(in: .whitespacesAndNewlines)
        message = rest.isEmpty ? (text.isEmpty ? "The server reported an error." : text) : rest
    }

    /// The server did not run the command because it lacks it, or because this user may not run it.
    var isCommandUnavailable: Bool {
        let message = message.lowercased()
        return message.contains("unknown command") || message.contains("unknown subcommand")
            || code == "NOPERM" && message.contains("to run")
    }

    /// Text for a cell inside a larger result.
    var inlineText: String { "(error) " + (code.map { "\($0) " } ?? "") + message }

    func serverError(position: Int? = nil) -> DBError {
        let isRedirection = code == "MOVED" || code == "ASK"
        return .server(ServerError(message: message, code: code,
                                   hint: isRedirection ? "The key lives in another node of the cluster. Connect to that node." : nil,
                                   position: position))
    }
}
