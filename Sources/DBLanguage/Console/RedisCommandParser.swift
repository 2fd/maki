import DBCore
import Foundation

public struct RedisCommand: Sendable, Hashable {
    /// The command name and its arguments, exactly as they go to the server. Never empty.
    public let arguments: [Data]
    /// UTF-16 offsets of the line in the source.
    public let range: Range<Int>

    /// Command name in uppercase. Bytes outside ASCII become U+FFFD, so an unusual name never equals a known one.
    public var name: String { Self.keyword(arguments[0]) }

    /// Argument in ASCII uppercase, to compare subcommands and options; nil when it does not exist.
    public func keyword(at index: Int) -> String? { arguments.indices.contains(index) ? Self.keyword(arguments[index]) : nil }

    private static func keyword(_ data: Data) -> String {
        String(String.UnicodeScalarView(data.map { byte in
            byte >= 0x80 ? "\u{FFFD}" : Unicode.Scalar(byte >= 0x61 && byte <= 0x7A ? byte & ~0x20 : byte)
        }))
    }
}

public enum RedisCommandParser {
    /// One command per line, with `redis-cli` quoting. Blank lines are skipped; there are no comments.
    /// - Throws: `DBError.syntax` with the UTF-16 position in `text`.
    public static func parse(_ text: String) throws -> [RedisCommand] {
        let units = Array(text.utf16)
        return try ConsoleLine.lines(in: units).map { range in
            let line = ConsoleLine(units: units, range: range)
            if let failure = line.failure { throw failure.error }
            return RedisCommand(arguments: line.arguments.map(\.bytes), range: range)
        }
    }
}
