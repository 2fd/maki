/// One line of the consoles of Redis and Memcached, split like `redis-cli` does.
struct ConsoleCommand {
    struct Argument {
        var range: Range<Int>
        /// Without quotes and escapes.
        var value: [UInt8] = []
        /// Offset of each byte of `value` in the text, plus one past the end.
        var origins: [Int] = []
        var lowercased: String { String(decoding: value, as: UTF8.self).lowercased() }
    }

    var arguments: [Argument] = []
    var name: String { arguments.first?.lowercased ?? "" }
}

/// Reads commands from any text, one per line.
struct ConsoleReader {
    let bytes: [UInt8]
    private let quotesSpanLines: Bool
    private var position = 0
    private var hasOpenQuote = false

    private init(_ bytes: [UInt8], quotesSpanLines: Bool) {
        self.bytes = bytes
        self.quotesSpanLines = quotesSpanLines
    }

    /// A quote that is not closed is an error, and nothing says whether it ends with the line. Then `body` gets both readings.
    static func readEach(_ bytes: [UInt8], _ body: (inout ConsoleReader) -> Void) {
        var reader = ConsoleReader(bytes, quotesSpanLines: false)
        body(&reader)
        guard reader.hasOpenQuote else { return }
        reader = ConsoleReader(bytes, quotesSpanLines: true)
        body(&reader)
    }

    mutating func next() -> ConsoleCommand? {
        guard position < bytes.count else { return nil }
        var command = ConsoleCommand()
        while position < bytes.count {
            let byte = bytes[position]
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                position += 1
                break
            }
            // A commented command may still hold a password.
            if byte <= UInt8(ascii: " ") || (command.arguments.isEmpty && "#/-".utf8.contains(byte)) { position += 1; continue }
            command.arguments.append(argument())
        }
        return command
    }

    /// The rest of the line, or `count` bytes if that is more. For data that comes after a command.
    mutating func block(of count: Int) -> Range<Int> {
        if position > 0, position < bytes.count, bytes[position - 1] == UInt8(ascii: "\r"), bytes[position] == UInt8(ascii: "\n") { position += 1 }
        let start = position
        let lineEnd = bytes[start...].firstIndex { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") } ?? bytes.count
        position = max(lineEnd, start + min(max(count, 0), bytes.count - start))
        return start..<position
    }

    private mutating func argument() -> ConsoleCommand.Argument {
        var argument = ConsoleCommand.Argument(range: position..<position)
        var end = position
        var quote: UInt8?
        func append(_ byte: UInt8, length: Int) {
            argument.value.append(byte)
            argument.origins.append(position)
            position += length
            end = position
        }
        while position < bytes.count {
            let byte = bytes[position]
            if byte == UInt8(ascii: "\n"), !quotesSpanLines { break }
            if byte == UInt8(ascii: "\\"), quote != nil, position + 1 < bytes.count {
                if let code = hexEscape() {
                    append(code, length: 4)
                } else {
                    // The others only matter as separators.
                    append("nrt".utf8.contains(bytes[position + 1]) ? UInt8(ascii: "\n") : bytes[position + 1], length: 2)
                }
            } else if byte == quote {
                quote = nil
                position += 1
            } else if quote == nil, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
                position += 1
            } else if quote == nil, byte <= UInt8(ascii: " ") {
                break
            } else {
                append(byte, length: 1)
            }
        }
        if quote != nil { hasOpenQuote = true }
        argument.origins.append(end)
        argument.range = argument.range.lowerBound..<position
        return argument
    }

    private func hexEscape() -> UInt8? {
        guard position + 3 < bytes.count, bytes[position + 1] == UInt8(ascii: "x") else { return nil }
        return UInt8(String(decoding: bytes[position + 2...position + 3], as: UTF8.self), radix: 16)
    }
}

/// Finds credentials in the values that both consoles store: JSON, `password=hunter2` and the like.
enum ConsoleContentFinder {
    static func scan(_ bytes: [UInt8], into found: inout FoundSecrets) {
        var finder = StatementSecretFinder(dialect: .mongo, found: FoundSecrets())
        ConsoleReader.readEach(bytes) { reader in
            while let command = reader.next() {
                for argument in command.arguments {
                    if startsDocument(at: argument.range.lowerBound, in: bytes) {
                        // JSON without quotes around it is not one argument, and it may have several lines.
                        return finder.scanContent(bytes, argument.range.lowerBound..<bytes.count)
                    }
                    if mayHaveNames(argument.value) { finder.scanContent(argument.value, argument.value.indices, origins: argument.origins) }
                }
            }
        }
        found.add(finder.found)
    }

    /// `{"`, `[{` and so on, but not the `{user:7}:name` of a cluster key.
    private static func startsDocument(at index: Int, in bytes: [UInt8]) -> Bool {
        guard "{[".utf8.contains(bytes[index]) else { return false }
        return bytes[(index + 1)...].first { $0 > UInt8(ascii: " ") }.map("\"'{[".utf8.contains) == true
    }

    /// A key such as `user:password:7` is not a name with a value.
    private static func mayHaveNames(_ value: [UInt8]) -> Bool {
        guard let first = value.first, let last = value.last else { return false }
        return value.contains { $0 <= UInt8(ascii: " ") || $0 == UInt8(ascii: "=") || $0 == UInt8(ascii: "\"") }
            || ("{[".utf8.contains(first) && "}]".utf8.contains(last))
    }
}
