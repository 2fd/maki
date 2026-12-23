import DBLanguage
import Foundation

enum BracketMatcher {
    /// The bracket next to the cursor and its partner, as offsets. The one before the cursor wins.
    /// Brackets inside strings and comments do not count.
    static func pair(at cursor: Int, in text: NSString, tokens: [HighlightToken]) -> (Int, Int)? {
        for offset in [cursor - 1, cursor] {
            guard offset >= 0, offset < text.length, let bracket = Bracket(text.character(at: offset)) else { continue }
            let index = tokens.partitioningIndex { $0.range.upperBound > offset }
            guard index < tokens.count, tokens[index].kind == .operator, tokens[index].range.contains(offset) else { continue }
            if let partner = partner(of: bracket, at: offset, tokenIndex: index, in: text, tokens: tokens) { return (offset, partner) }
        }
        return nil
    }

    private struct Bracket {
        var opening: UInt16, closing: UInt16
        var isOpening: Bool

        init?(_ unit: UInt16) {
            switch unit {
            case 0x28, 0x29: (opening, closing) = (0x28, 0x29)
            case 0x5B, 0x5D: (opening, closing) = (0x5B, 0x5D)
            case 0x7B, 0x7D: (opening, closing) = (0x7B, 0x7D)
            default: return nil
            }
            isOpening = unit == opening
        }
    }

    private static func partner(of bracket: Bracket, at start: Int, tokenIndex: Int, in text: NSString, tokens: [HighlightToken]) -> Int? {
        let step = bracket.isOpening ? 1 : -1
        var depth = 0
        var index = tokenIndex
        while tokens.indices.contains(index) {
            defer { index += step }
            guard tokens[index].kind == .operator else { continue }
            let offsets = Array(tokens[index].range)
            for offset in bracket.isOpening ? offsets : offsets.reversed() where offset < text.length {
                guard bracket.isOpening ? offset >= start : offset <= start else { continue }
                switch text.character(at: offset) {
                case bracket.opening: depth += step
                case bracket.closing: depth -= step
                default: continue
                }
                if depth == 0 { return offset }
            }
        }
        return nil
    }
}

extension Array {
    /// First index whose element satisfies `condition`, in an array where all the ones after it do too.
    func partitioningIndex(where condition: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if condition(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
