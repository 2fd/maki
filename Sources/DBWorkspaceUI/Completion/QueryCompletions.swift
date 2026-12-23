import DBCore
import DBDesign
import DBLanguage
import Foundation

/// Suggestions for the query editor (QRY-1): the words of the language, and the names that the catalog knows.
@MainActor
struct QueryCompletions {
    let catalog: SchemaCatalog
    let language: QueryLanguage
    /// False when the tab uses another database: the catalog would offer the wrong names.
    let usesCatalog: Bool

    private nonisolated static let maximumItems = 100

    /// - Parameter cursor: UTF-16 offset.
    func list(in text: String, at cursor: Int) async -> EditorCompletionList? {
        let words: (range: Range<Int>, prefix: String, candidates: [CompletionCandidate])?
        switch language {
        case .sql(let dialect): words = await SQLCompletions(catalog: catalog, dialect: dialect, usesCatalog: usesCatalog).candidates(in: text, at: cursor)
        case .mongo: words = await MongoCompletions(catalog: catalog, usesCatalog: usesCatalog).candidates(in: text, at: cursor)
        case .redis, .memcached: words = consoleCandidates(in: text, at: cursor)
        }
        guard let words, !Task.isCancelled else { return nil }
        let items = await Self.ranked(words.candidates, prefix: words.prefix)
        return items.isEmpty ? nil : EditorCompletionList(range: words.range, items: items)
    }

    /// Thousands of names take a while, so not on the main thread.
    @concurrent
    private static func ranked(_ candidates: [CompletionCandidate], prefix: String) async -> [EditorCompletion] {
        let found = FuzzyMatcher.rank(candidates, query: prefix) { $0.item.label }.enumerated()
            .map { (score: $0.element.match.score + $0.element.item.weight, position: $0.offset, item: $0.element.item.item) }
            .sorted { ($0.score, $1.position) > ($1.score, $0.position) }
        var seen: Set<String> = [], items: [EditorCompletion] = []
        for (_, _, item) in found where items.count < maximumItems && seen.insert(item.insertion).inserted { items.append(item) }
        return items
    }

    /// Only the first word of a line is a command. The rest are keys and values, which nobody lists.
    private func consoleCandidates(in text: String, at cursor: Int) -> (Range<Int>, String, [CompletionCandidate])? {
        let word = CurrentWord(in: text as NSString, cursor: cursor)
        guard word.isFirstInLine else { return nil }
        return (word.range, word.text, CompletionCandidate.keywords(Vocabulary.keywords(for: language), like: word.text))
    }
}

struct CompletionCandidate: Sendable {
    let item: EditorCompletion
    /// Added to the score of the match: what fits best in this place of the statement goes first, unless another one is much closer
    /// to what is written.
    var weight = 0

    static let likely = 60, fitting = 30

    /// The keywords in the case that the user types. Otherwise the list would stay open on a word that is already complete.
    static func keywords(_ words: [String], like prefix: String, weight: Int = 0) -> [CompletionCandidate] {
        let isLowercase = prefix.first?.isLowercase == true
        return words.map { CompletionCandidate(item: EditorCompletion(isLowercase ? $0.lowercased() : $0, kind: .keyword), weight: weight) }
    }

    static func functions(_ words: [String], detail: String? = nil, weight: Int = 0) -> [CompletionCandidate] {
        words.map { CompletionCandidate(item: EditorCompletion($0, detail: detail, kind: .function), weight: weight) }
    }
}

/// The word before the cursor, for languages where words are only letters, digits, `_` and `$`.
struct CurrentWord {
    /// UTF-16 offsets.
    let range: Range<Int>
    let text: String
    let isFirstInLine: Bool

    init(in source: NSString, cursor: Int) {
        let cursor = min(max(cursor, 0), source.length)
        var start = cursor
        while start > 0, cursor - start < 256, Self.isWordUnit(source.character(at: start - 1)) { start -= 1 }
        range = start..<cursor
        text = source.substring(with: NSRange(start..<cursor))
        var before = start
        while before > 0, source.character(at: before - 1) == 0x20 || source.character(at: before - 1) == 0x09 { before -= 1 }
        isFirstInLine = before == 0 || source.character(at: before - 1) == 0x0A || source.character(at: before - 1) == 0x0D
    }

    static func isWordUnit(_ unit: unichar) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x24: true
        default: unit > 0x7F
        }
    }
}
