import Foundation

public struct FuzzyMatch: Sendable, Hashable {
    /// Higher is better. Only comparable between matches of the same query.
    public let score: Int
    /// Matched pieces of the candidate, in order and without touching each other.
    public let ranges: [Range<String.Index>]
}

/// Finds the letters of a query, in order, inside a name. Ignores case and accents. Prefers whole runs, starts of words
/// (`user_orders`, `userOrders`) and short names.
public enum FuzzyMatcher {
    /// `nil` when some letter is missing. A blank query matches everything with score 0.
    public static func match(_ query: String, in candidate: String) -> FuzzyMatch? {
        match(keys(of: query, limit: maximumQuery).map(\.key), in: candidate)
    }

    /// The items that match, best first. Items with the same score keep their order.
    public static func rank<Item>(_ items: [Item], query: String, limit: Int = .max, text: (Item) -> String) -> [(item: Item, match: FuzzyMatch)] {
        let query = keys(of: query, limit: maximumQuery).map(\.key)
        let matches = items.enumerated().compactMap { offset, item in
            match(query, in: text(item)).map { (offset: offset, item: item, match: $0) }
        }
        return matches
            .sorted { ($0.match.score, $1.offset) > ($1.match.score, $0.offset) }
            .prefix(max(limit, 0))
            .map { ($0.item, $0.match) }
    }

    // MARK: Scoring

    private static let maximumQuery = 64, maximumCandidate = 256
    private static let matched = 16, consecutive = 14, atStart = 14, atWord = 10, gapStart = -5, gapStep = -1

    private struct Key {
        /// The first scalar of the character, without case or accents.
        var key: UInt32
        var index: String.Index
        var bonus: Int
    }

    private static func match(_ query: [UInt32], in candidate: String) -> FuzzyMatch? {
        guard !query.isEmpty else { return FuzzyMatch(score: 0, ranges: []) }
        let keys = keys(of: candidate, limit: maximumCandidate, keepsSpaces: true)
        guard isSubsequence(query, of: keys) else { return nil }

        // `row[j]`: best score of the query so far with its last letter on `j`. `parents` allows walking back.
        let count = keys.count
        var row: [Int?] = keys.indices.map { index in
            keys[index].key == query[0] ? matched + keys[index].bonus + max(gapStep * index, -12) : nil
        }
        var parents = [Int](repeating: -1, count: query.count * count)
        for letter in query.indices.dropFirst() {
            var next = [Int?](repeating: nil, count: count)
            var distant: (score: Int, index: Int)?
            for index in 1..<max(count, 1) {
                if let current = distant { distant = (current.score + gapStep, current.index) }
                if index >= 2, let score = row[index - 2], score + gapStart > distant?.score ?? .min { distant = (score + gapStart, index - 2) }
                guard keys[index].key == query[letter] else { continue }
                var best = distant
                if let score = row[index - 1], score + consecutive > best?.score ?? .min { best = (score + consecutive, index - 1) }
                guard let best else { continue }
                next[index] = best.score + matched + keys[index].bonus
                parents[letter * count + index] = best.index
            }
            row = next
        }
        guard let end = keys.indices.filter({ row[$0] != nil }).max(by: { (row[$0] ?? 0, $1) < (row[$1] ?? 0, $0) }), let score = row[end] else { return nil }

        var positions = [end]
        for letter in query.indices.dropFirst().reversed() { positions.append(parents[letter * count + positions[positions.count - 1]]) }
        return FuzzyMatch(score: score * 4 - (count - query.count), ranges: ranges(of: positions.reversed(), keys: keys, in: candidate))
    }

    private static func isSubsequence(_ query: [UInt32], of keys: [Key]) -> Bool {
        var remaining = query[...]
        for key in keys where key.key == remaining.first { remaining.removeFirst() }
        return remaining.isEmpty
    }

    private static func ranges(of positions: [Int], keys: [Key], in candidate: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for position in positions {
            let start = keys[position].index
            let end = candidate.index(after: start)
            if let last = ranges.last, last.upperBound == start { ranges[ranges.count - 1] = last.lowerBound..<end } else { ranges.append(start..<end) }
        }
        return ranges
    }

    private static func keys(of text: String, limit: Int, keepsSpaces: Bool = false) -> [Key] {
        var keys: [Key] = []
        var previous: Unicode.Scalar?
        for index in text.indices {
            guard keys.count < limit else { break }
            let scalar = text.unicodeScalars[index]
            defer { previous = scalar }
            if !keepsSpaces, scalar.properties.isWhitespace { continue }
            keys.append(Key(key: folded(scalar), index: index, bonus: bonus(for: scalar, after: previous)))
        }
        return keys
    }

    private static func bonus(for scalar: Unicode.Scalar, after previous: Unicode.Scalar?) -> Int {
        guard let previous else { return atStart }
        if !isWordPart(previous) { return atWord }
        return scalar.properties.isUppercase && !previous.properties.isUppercase ? atWord : 0
    }

    private static func isWordPart(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isAlphabetic || scalar.properties.numericType != nil }

    private static func folded(_ scalar: Unicode.Scalar) -> UInt32 {
        if scalar.isASCII { return (65...90).contains(scalar.value) ? scalar.value | 0x20 : scalar.value }
        let base = String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars.first ?? scalar
        return (base.properties.lowercaseMapping.unicodeScalars.first ?? base).value
    }
}

extension FuzzyMatch {
    /// The candidate with the matched letters in bold.
    public func highlighted(_ candidate: String) -> AttributedString {
        var text = AttributedString(candidate)
        for range in ranges {
            guard let start = AttributedString.Index(range.lowerBound, within: text), let end = AttributedString.Index(range.upperBound, within: text) else { continue }
            text[start..<end].inlinePresentationIntent = .stronglyEmphasized
        }
        return text
    }
}
