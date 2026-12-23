import Foundation

/// Glob matching over bytes with the rules of Redis: `*`, `?`, `[a-z]`, `[^a]` and `\` to escape. Its cost is at most
/// proportional to pattern × text, whatever the number of stars.
struct GlobPattern {
    private enum Token {
        case any, one
        case byte(UInt8)
        case set([ClosedRange<UInt8>], isNegated: Bool)

        func matches(_ byte: UInt8) -> Bool {
            switch self {
            case .any, .one: true
            case .byte(let expected): byte == expected
            case .set(let ranges, let isNegated): ranges.contains { $0.contains(byte) } != isNegated
            }
        }
    }

    private let tokens: [Token]

    init(_ pattern: String) {
        let bytes = Array(pattern.utf8)
        var tokens: [Token] = [], index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "*"): tokens.append(.any)
            case UInt8(ascii: "?"): tokens.append(.one)
            case UInt8(ascii: "\\") where index + 1 < bytes.count:
                index += 1
                tokens.append(.byte(bytes[index]))
            case UInt8(ascii: "["):
                guard let (set, end) = Self.set(in: bytes, from: index + 1) else { fallthrough }
                tokens.append(set)
                index = end
            default: tokens.append(.byte(bytes[index]))
            }
            index += 1
        }
        self.tokens = tokens
    }

    /// `end` is the closing bracket. `nil` when there is none.
    private static func set(in bytes: [UInt8], from start: Int) -> (token: Token, end: Int)? {
        guard let end = bytes[start...].firstIndex(of: UInt8(ascii: "]")) else { return nil }
        var index = start, ranges: [ClosedRange<UInt8>] = []
        let isNegated = bytes[start] == UInt8(ascii: "^")
        if isNegated { index += 1 }
        while index < end {
            if index + 2 < end, bytes[index + 1] == UInt8(ascii: "-") {
                ranges.append(min(bytes[index], bytes[index + 2])...max(bytes[index], bytes[index + 2]))
                index += 3
            } else {
                ranges.append(bytes[index]...bytes[index])
                index += 1
            }
        }
        return (.set(ranges, isNegated: isNegated), end)
    }

    func matches(_ text: Data) -> Bool {
        let bytes = Array(text)
        var token = 0, index = 0
        /// Where to go back to when the text after the last star does not match.
        var retry: (token: Int, index: Int)?
        while index < bytes.count {
            if token < tokens.count, case .any = tokens[token] {
                token += 1
                retry = (token, index)
            } else if token < tokens.count, tokens[token].matches(bytes[index]) {
                token += 1
                index += 1
            } else if let last = retry {
                token = last.token
                index = last.index + 1
                retry = (token, index)
            } else {
                return false
            }
        }
        return tokens[token...].allSatisfy { if case .any = $0 { true } else { false } }
    }
}
