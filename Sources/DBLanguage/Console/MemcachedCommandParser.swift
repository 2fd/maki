import DBCore
import Foundation

public enum MemcachedCommandParser {
    /// One command per line. Storage commands carry the value on the same line, in quotes:
    /// `set key flags expiration "value"`. A byte count before the value is optional and must match.
    /// - Throws: `DBError.syntax` with the UTF-16 position in `text`.
    public static func parse(_ text: String) throws -> [MemcachedCommand] {
        let units = Array(text.utf16)
        return try ConsoleLine.lines(in: units).map { range in
            let line = ConsoleLine(units: units, range: range)
            if let failure = line.failure { throw failure.error }
            do throws(ConsoleLine.Failure) {
                var reader = Reader(line: line)
                return try reader.command()
            } catch {
                throw error.error
            }
        }
    }
}

private struct Reader {
    typealias Failure = ConsoleLine.Failure

    private var remaining: ArraySlice<ConsoleLine.Argument>
    /// Where the line ends, for errors about something that is missing.
    private let end: Int

    init(line: ConsoleLine) {
        remaining = line.arguments[...]
        end = line.range.upperBound
    }

    mutating func command() throws(Failure) -> MemcachedCommand {
        let verb = try argument("a command")
        guard !verb.isQuoted, let name = String(data: verb.bytes, encoding: .utf8)?.lowercased() else {
            throw Failure(message: "Unknown command.", position: verb.range.lowerBound)
        }
        let command: MemcachedCommand
        switch name {
        case "get", "gets": command = .get(keys: try keys(), withCAS: name == "gets")
        case "gat", "gats":
            let expiration = try number("the expiration in seconds", as: Int64.self)
            command = .getAndTouch(expiration: expiration, keys: try keys(), withCAS: name == "gats")
        case "set", "add", "replace", "append", "prepend", "cas": command = .store(try storage(name))
        case "delete": command = .delete(key: try key())
        case "incr": command = .increment(key: try key(), by: try number("the amount", as: UInt64.self))
        case "decr": command = .decrement(key: try key(), by: try number("the amount", as: UInt64.self))
        case "touch": command = .touch(key: try key(), expiration: try number("the expiration in seconds", as: Int64.self))
        case "flush_all":
            command = .flushAll(delay: remaining.isEmpty ? nil : try number("the delay in seconds", as: UInt32.self))
        case "stats": command = .stats(arguments: try words())
        case "version": command = .version
        case "verbosity": command = .verbosity(level: try number("the verbosity level", as: UInt32.self))
        case "lru_crawler": command = .metadump(classes: try metadumpClasses())
        default:
            guard let meta = MemcachedMeta.Verb(rawValue: name) else {
                throw Failure(message: "Unknown command.", position: verb.range.lowerBound)
            }
            command = .meta(try metaCommand(meta))
        }
        if let extra = remaining.first {
            let isNoReply = extra.bytes == Data("noreply".utf8)
            throw Failure(message: isNoReply ? "\"noreply\" is not supported: the response shows whether the command worked."
                                             : "Unexpected argument.", position: extra.range.lowerBound)
        }
        return command
    }

    // MARK: Commands with a data block

    private mutating func storage(_ name: String) throws(Failure) -> MemcachedStorage {
        let key = try key()
        let flags = try number("the flags", as: UInt32.self)
        let expiration = try number("the expiration in seconds", as: Int64.self)
        let valueIndex = remaining.firstIndex(where: \.isQuoted) ?? remaining.endIndex
        let numbersBeforeValue = remaining[..<valueIndex].count
        let verb: MemcachedStorage.Verb
        var count: (value: Int, position: Int)?
        if numbersBeforeValue > (name == "cas" ? 1 : 0) { count = try byteCount() }
        switch name {
        case "add": verb = .add
        case "replace": verb = .replace
        case "append": verb = .append
        case "prepend": verb = .prepend
        case "cas": verb = .cas(unique: try number("the CAS value", as: UInt64.self))
        default: verb = .set
        }
        return MemcachedStorage(verb: verb, key: key, flags: flags, expiration: expiration, value: try value(count: count))
    }

    private mutating func metaCommand(_ verb: MemcachedMeta.Verb) throws(Failure) -> MemcachedMeta {
        if verb == .noop { return MemcachedMeta(verb: verb, key: nil, flags: [], value: nil) }
        let key = try key()
        var count: (value: Int, position: Int)?
        if verb == .set, let first = remaining.first, !first.isQuoted, first.bytes.allSatisfy({ (0x30...0x39).contains($0) }) {
            count = try byteCount()
        }
        var flags: [String] = []
        while let flag = remaining.first, !(verb == .set && flag.isQuoted) {
            let text = try word("a flag")
            guard let letter = text.utf8.first, letter | 0x20 >= 0x61, letter | 0x20 <= 0x7A else {
                throw Failure(message: "A flag starts with a letter.", position: flag.range.lowerBound)
            }
            // Quiet mode hides responses, so the reply could not be matched to the command.
            if letter == 0x71 { throw Failure(message: "The quiet flag \"q\" is not supported.", position: flag.range.lowerBound) }
            flags.append(text)
        }
        return MemcachedMeta(verb: verb, key: key, flags: flags, value: verb == .set ? try value(count: count) : nil)
    }

    private mutating func byteCount() throws(Failure) -> (value: Int, position: Int) {
        let position = remaining.first?.range.lowerBound ?? end
        return (try number("the byte count", as: Int.self), position)
    }

    private mutating func value(count: (value: Int, position: Int)?) throws(Failure) -> Data {
        guard let argument = remaining.first, argument.isQuoted else {
            throw Failure(message: "Write the value at the end of the line, in quotes.", position: remaining.first?.range.lowerBound ?? end)
        }
        remaining.removeFirst()
        if let count, count.value != argument.bytes.count {
            throw Failure(message: "The value has \(argument.bytes.count) bytes, not \(count.value). The count is optional.",
                          position: count.position)
        }
        return argument.bytes
    }

    // MARK: Arguments

    private mutating func argument(_ expected: String) throws(Failure) -> ConsoleLine.Argument {
        guard let argument = remaining.popFirst() else { throw Failure(message: "Expected \(expected).", position: end) }
        return argument
    }

    private mutating func key() throws(Failure) -> Data {
        let argument = try argument("a key")
        let position = argument.range.lowerBound
        guard !argument.bytes.isEmpty else { throw Failure(message: "The key is empty.", position: position) }
        guard argument.bytes.count <= MemcachedCommand.maximumKeyLength else {
            throw Failure(message: "A key can have at most \(MemcachedCommand.maximumKeyLength) bytes.", position: position)
        }
        guard MemcachedCommand.isValidKey(argument.bytes) else {
            throw Failure(message: "A key cannot contain spaces or control characters.", position: position)
        }
        return argument.bytes
    }

    private mutating func keys() throws(Failure) -> [Data] {
        var keys = [try key()]
        while !remaining.isEmpty { keys.append(try key()) }
        return keys
    }

    /// Printable ASCII without spaces: it goes to the server as part of the command line.
    private mutating func word(_ expected: String) throws(Failure) -> String {
        let argument = try argument(expected)
        guard !argument.bytes.isEmpty, argument.bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
            throw Failure(message: "Expected \(expected) without spaces or special characters.", position: argument.range.lowerBound)
        }
        return String(decoding: argument.bytes, as: UTF8.self)
    }

    private mutating func words() throws(Failure) -> [String] {
        var words: [String] = []
        while !remaining.isEmpty { words.append(try word("an argument")) }
        return words
    }

    private mutating func number<Number: FixedWidthInteger>(_ expected: String, as type: Number.Type) throws(Failure) -> Number {
        let argument = try argument(expected)
        guard let number = Number(String(decoding: argument.bytes, as: UTF8.self)) else {
            throw Failure(message: "Expected \(expected) as a number.", position: argument.range.lowerBound)
        }
        return number
    }

    private mutating func metadumpClasses() throws(Failure) -> String {
        let position = remaining.first?.range.lowerBound ?? end
        guard try word("\"metadump\"").lowercased() == "metadump" else {
            throw Failure(message: "Only \"lru_crawler metadump\" is supported.", position: position)
        }
        let classesPosition = remaining.first?.range.lowerBound ?? end
        let classes = try word("\"all\", \"hash\" or a list of slab classes")
        let isList = classes.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { UInt8($0) != nil && !$0.hasPrefix("+") }
        guard classes == "all" || classes == "hash" || isList else {
            throw Failure(message: "Expected \"all\", \"hash\" or a list of slab classes.", position: classesPosition)
        }
        return classes
    }
}
