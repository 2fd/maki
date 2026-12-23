import DBCore
import DBLanguage
import Foundation
import Testing

private let fragments: [String] = [
    "'", "\"", "`", "\\", "$", "$$", "$a$", "/*", "*/", "/*!", "/*M!", "--", "-- ", "#", "//", ";", "\n", "\r", "\r\n", " ", "\t", "\0", "\u{B}",
    "(", ")", "[", "]", "{", "}", ",", ".", ":", "::", "+", "-", "@", "@@", "?", "!", "<", ">", "=", "|", "&", "%", "^", "~",
    "E'", "e'", "B'", "x'", "N'", "U&'", "U&\"", "_utf8'", "0x", "0b", "1", "42", "1.", "1.e", "1e5", ".5", "1_0", "10n",
    "SELECT", "FROM", "a", "t.x", "b", "é", "😀", "\u{A0}", "e\u{301}", "\u{212A}", "DELIMITER $$\n", "DELIMITER ;\n", "CREATE FUNCTION f ", "BEGIN", "END",
    "CASE", "WITH", "AS", "JOIN", "db", "db.a.find(", "show ", "ObjectId(", "new ", "Date(", "/a/i", "{a: ", "$gt", "null", "\\x4", "\\u{1", "\\ud83d",
    "set k 0 0 ", "get ", "ms k ", "noreply", "\"$numberLong\": ", "'5'",
]

private func randomText(_ generator: inout SplitMix) -> String {
    (0..<Int.random(in: 0...40, using: &generator)).map { _ in fragments.randomElement(using: &generator)! }.joined()
}

private let languages: [QueryLanguage] = [.sql(.postgres), .sql(.mysql), .redis, .memcached, .mongo]

private let samples = [
    "SELECT E'a\\'b' -- c\n'd', $tag$ x $tag$, U&\"é\" FROM t /* a /* b */ c */; CREATE FUNCTION f() BEGIN ATOMIC SELECT 1; END;",
    "DELIMITER $$\nSELECT `a``b`, 'it\\'s', t.x'41', 1.e5, @@global.x /*!50001 y */ -- z\n$$\nDELIMITER ;\nSELECT 1",
    "SET \"k\\x00\\n\" 'v\\'' plain\nGET 😀", "set k 1 2 3 \"a\\x41b\"\nms k T0 'v'\nstats items",
    "db.getCollection('é').find({a: /[/]x/i, 'b\\u{1F600}': [1, -2.5e3, NumberLong('5')], c: {$date: '2020-01-01'}}).sort({a: 1}) // x\nshow dbs",
]

/// Runs every entry point and checks what must hold for any input.
private func exercise(_ text: String) {
    let units = Array(text.utf16)
    for dialect in SQLDialect.allCases {
        let tokens = SQLLexer.tokenize(text, dialect: dialect)
        #expect(tokens.map(\.text).joined().utf8.elementsEqual(text.utf8), "\(text.debugDescription)")
        #expect(tokens.map(\.range.count).reduce(0, +) == units.count, "\(text.debugDescription)")
        #expect(zip(tokens, tokens.dropFirst()).allSatisfy { $0.range.upperBound == $1.range.lowerBound })
        #expect(tokens.allSatisfy { !$0.range.isEmpty && ($0.kind != .invalid || $0.defect != nil) })
        for cursor in [0, units.count / 2, units.count] {
            let context = SQLContext(text: text, cursor: cursor, dialect: dialect)
            #expect(context.prefixRange.upperBound == cursor)
        }
    }
    for language in languages {
        var end = 0
        for statement in StatementSplitter.split(text, language: language) {
            #expect(statement.range.lowerBound >= end && statement.range.upperBound <= units.count && !statement.range.isEmpty)
            #expect(slice(text, statement.range).utf8.elementsEqual(statement.text.utf8))
            end = statement.range.upperBound
        }
        end = 0
        for token in SyntaxHighlighter.tokens(in: text, language: language) {
            #expect(token.range.lowerBound >= end && token.range.upperBound <= units.count && !token.range.isEmpty, "\(text.debugDescription)")
            end = token.range.upperBound
        }
        _ = StatementSplitter.statement(at: units.count / 3, in: text, language: language)
    }
    expectSyntaxErrorsInside(units.count) { _ = try RedisCommandParser.parse(text) }
    expectSyntaxErrorsInside(units.count) { _ = try MemcachedCommandParser.parse(text) }
    expectSyntaxErrorsInside(units.count) { _ = try MongoQueryParser.parseAll(text) }
    expectSyntaxErrorsInside(units.count) {
        let value = try MongoValue(extendedJSON: text)
        let printed = value.extendedJSON(.canonical)
        #expect(try MongoValue(extendedJSON: printed).extendedJSON(.canonical) == printed, "\(text.debugDescription)")
    }
}

private func expectSyntaxErrorsInside(_ count: Int, _ body: () throws -> Void) {
    do {
        try body()
    } catch DBError.syntax(_, let position) {
        #expect(position.map { (0...count).contains($0) } ?? true)
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}

@Suite struct FuzzTests {
    @Test(arguments: 0..<8) func randomFragments(seed: Int) {
        var generator = SplitMix(state: UInt64(seed))
        for _ in 0..<400 { exercise(randomText(&generator)) }
    }

    @Test func truncatedAndMutatedSamples() {
        var generator = SplitMix(state: 99)
        for sample in samples {
            for end in sample.indices { exercise(String(sample[..<end])) }
            for start in sample.indices { exercise(String(sample[start...])) }
            for _ in 0..<200 {
                var characters = Array(sample.unicodeScalars)
                let index = Int.random(in: 0..<characters.count, using: &generator)
                if Bool.random(using: &generator) { characters.remove(at: index) } else {
                    characters.insert(contentsOf: fragments.randomElement(using: &generator)!.unicodeScalars, at: index)
                }
                exercise(String(String.UnicodeScalarView(characters)))
            }
        }
    }

    /// Splitting must not change what a statement means: read alone, it has the same tokens as inside the text. The only
    /// exception is a MySQL statement that ends in `--`, which starts a comment at the end of a text but not before `;`.
    @Test func statementsReadTheSameAlone() {
        var generator = SplitMix(state: 7)
        for _ in 0..<2_000 {
            let text = randomText(&generator)
            for dialect in SQLDialect.allCases where !text.contains("DELIMITER") && !(dialect == .mysql && text.contains("--;")) {
                let all = SQLLexer.tokenize(text, dialect: dialect)
                for statement in StatementSplitter.split(text, language: .sql(dialect)) {
                    let inside = all.filter { statement.range.contains($0.range.lowerBound) }.map(\.text)
                    #expect(SQLLexer.tokenize(statement.text, dialect: dialect).map(\.text) == inside, "\(text.debugDescription)")
                }
            }
        }
    }

    /// Inputs that make naive scanners quadratic.
    @Test(arguments: ["+", "-", "'", "\"", "$", "$a$", "$a", "/*", "*/", "/", "'a'\n", "'a'\n--\n", "(", "((SELECT ", "1.e", "0x", "\\", "@@", "{", "[", "db.",
                      "a.", "ObjectId(", "\"\\x4", "{a:", "a ", "DELIMITER a\n", "/*!", "`", "e'", "#", "WITH a AS (", "SELECT * FROM a,"])
    func repeatedInputIsLinear(fragment: String) {
        let text = String(repeating: fragment, count: 60_000 / fragment.utf16.count)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for language in languages {
                _ = StatementSplitter.split(text, language: language)
                _ = SyntaxHighlighter.tokens(in: text, language: language)
            }
            for dialect in SQLDialect.allCases { _ = SQLContext(text: text, cursor: text.utf16.count, dialect: dialect) }
            _ = try? RedisCommandParser.parse(text)
            _ = try? MemcachedCommandParser.parse(text)
            _ = try? MongoQueryParser.parseAll(text)
            _ = try? MongoValue(extendedJSON: text)
        }
        #expect(elapsed < .seconds(10), "\(fragment.debugDescription) took \(elapsed)")
    }
}
