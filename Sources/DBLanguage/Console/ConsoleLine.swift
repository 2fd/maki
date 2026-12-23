import DBCore
import Foundation

/// Splits a console line into arguments with the quoting rules of `redis-cli`: double quotes accept `\n`, `\r`, `\t`,
/// `\b`, `\a` and `\xNN`; single quotes only `\'`. A line break always ends the command.
struct ConsoleLine {
    struct Argument {
        var bytes: Data
        var range: Range<Int>
        var isQuoted: Bool
    }

    struct Failure: Error {
        var message: String
        var position: Int
        var error: DBError { .syntax(message: message, position: position) }
    }

    var arguments: [Argument] = []
    /// Set when the line is malformed; `arguments` has what came before.
    var failure: Failure?
    /// UTF-16 range without the blanks around it.
    var range: Range<Int>

    /// Ranges of the lines that are not blank, without the whitespace around them.
    static func lines(in units: [UInt16]) -> [Range<Int>] {
        units.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).compactMap { line in
            guard let first = line.firstIndex(where: { !$0.isSpace }), let last = line.lastIndex(where: { !$0.isSpace }) else { return nil }
            return first..<last + 1
        }
    }

    init(units: [UInt16], range: Range<Int>) {
        self.range = range
        var index = range.lowerBound
        while index < range.upperBound {
            if units[index].isSpace {
                index += 1
                continue
            }
            do {
                let argument = try Self.argument(in: units, from: index, to: range.upperBound)
                arguments.append(argument)
                index = argument.range.upperBound
            } catch {
                failure = error
                return
            }
        }
    }

    private static func argument(in units: [UInt16], from start: Int, to end: Int) throws(Failure) -> Argument {
        var bytes = Data()
        var plain = start..<start
        func flushed(_ range: Range<Int>) -> String.UTF8View { units.text(in: range).utf8 }
        var index = start
        var openQuote: Int?
        while index < end {
            let unit = units[index]
            guard let open = openQuote else {
                if unit.isSpace { break }
                if unit == .quote || unit == .doubleQuote {
                    bytes.append(contentsOf: flushed(plain))
                    openQuote = index
                    plain = index + 1..<index + 1
                } else {
                    plain = plain.lowerBound..<index + 1
                }
                index += 1
                continue
            }
            let mark = units[open]
            if unit == mark {
                if index + 1 < end, !units[index + 1].isSpace {
                    throw Failure(message: "Add a space after the closing quote.", position: index)
                }
                bytes.append(contentsOf: flushed(plain))
                return Argument(bytes: bytes, range: start..<index + 1, isQuoted: true)
            }
            if unit == .backslash, let escape = escape(in: units, at: index, end: end, mark: mark) {
                bytes.append(contentsOf: flushed(plain))
                if let byte = escape.byte { bytes.append(byte) }
                index += escape.length
                // An escaped character that means itself is copied with the text that follows it.
                plain = (escape.byte == nil ? index - 1 : index)..<index
                continue
            }
            index += 1
            plain = plain.lowerBound..<index
        }
        if let openQuote { throw Failure(message: "This quote is never closed.", position: openQuote) }
        bytes.append(contentsOf: flushed(plain))
        return Argument(bytes: bytes, range: start..<index, isQuoted: false)
    }

    /// `byte` is nil when the escaped character stands for itself.
    private static func escape(in units: [UInt16], at index: Int, end: Int, mark: UInt16) -> (byte: UInt8?, length: Int)? {
        guard index + 1 < end else { return nil }
        let escaped = units[index + 1]
        if mark == .quote { return escaped == .quote ? (nil, 2) : nil }
        switch escaped {
        case 0x6E /* n */: return (0x0A, 2)
        case 0x72 /* r */: return (0x0D, 2)
        case 0x74 /* t */: return (0x09, 2)
        case 0x62 /* b */: return (0x08, 2)
        case 0x61 /* a */: return (0x07, 2)
        case 0x78 /* x */ where index + 3 < end:
            if let high = units[index + 2].hexValue, let low = units[index + 3].hexValue { return (UInt8(high << 4 | low), 4) }
        default: break
        }
        return (nil, 2)
    }
}
