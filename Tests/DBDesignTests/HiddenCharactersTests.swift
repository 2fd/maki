import AppKit
import DBLanguage
import Foundation
import Testing
@testable import DBDesign

/// APR-3: what the user reads is what runs.
extension WindowTests {
    @MainActor @Suite
    struct HiddenCharactersTests {
        @Test(arguments: [
            "SELECT * FROM users WHERE name = 'José Ñandú ¿qué? ¡así! «hola»';\n\tAND x = 'über straße Łódź Şişli'",
            "INSERT INTO t VALUES ('数据库管理员', '東京タワー', '서울 특별시', 'こんにちは。')",
            "SELECT '😀 👍🏽 🇦🇷 ❤️ ⚡️ 👨‍👩‍👧‍👦 🧑🏽‍🚀 🏳️‍🌈 🏴‍☠️ 👩🏻‍❤️‍👨🏿 1️⃣ #️⃣ ↩︎'",
            "SELECT 'שלום עולם', 'مرحبا بالعالم', 'Привет', 'Καλημέρα', 'สวัสดีครับ', 'नमस्ते', 'Tiếng Việt'",
            "SELECT 'Tie\u{302}\u{301}ng Vie\u{323}\u{302}t', 'e\u{301}'",
            "SELECT 1 -- windows\r\nFROM t\r\n",
            "SELECT '⟨a|b⟩ ≤ ≠ → € © ™ ½'",
            "",
        ])
        func ordinaryTextStaysAsItIs(_ text: String) {
            let revealed = HiddenCharacters.reveal(text)
            #expect(Array(revealed.text.unicodeScalars) == Array(text.unicodeScalars))
            #expect(revealed.count == 0)
        }

        @Test(arguments: [
            ("a\u{0}b", "a⟨U+0000⟩b"), ("a\u{8}b", "a⟨U+0008⟩b"), ("a\u{1B}[2Jb", "a⟨U+001B⟩[2Jb"), ("a\u{7F}b", "a⟨U+007F⟩b"), ("a\u{9B}b", "a⟨U+009B⟩b"),
            ("-- ok\rDROP", "-- ok⟨U+000D⟩DROP"), ("a\u{B}b\u{C}c", "a⟨U+000B⟩b⟨U+000C⟩c"), ("a\u{85}b", "a⟨U+0085⟩b"), ("a\u{2028}b\u{2029}c", "a⟨U+2028⟩b⟨U+2029⟩c"),
            ("a\u{200B}b", "a⟨U+200B⟩b"), ("a\u{200C}b\u{200D}c", "a⟨U+200C⟩b⟨U+200D⟩c"), ("a\u{FEFF}b", "a⟨U+FEFF⟩b"), ("a\u{AD}b", "a⟨U+00AD⟩b"), ("a\u{2060}b", "a⟨U+2060⟩b"),
            ("a\u{202E}b\u{202C}", "a⟨U+202E⟩b⟨U+202C⟩"), ("\u{2066}a\u{2069}", "⟨U+2066⟩a⟨U+2069⟩"), ("a\u{200F}b\u{61C}c", "a⟨U+200F⟩b⟨U+061C⟩c"),
            ("a\u{A0}b", "a⟨U+00A0⟩b"), ("a\u{3000}b", "a⟨U+3000⟩b"), ("a\u{2009}b\u{202F}c", "a⟨U+2009⟩b⟨U+202F⟩c"), ("a\u{1680}b", "a⟨U+1680⟩b"),
            ("a\u{3164}b", "a⟨U+3164⟩b"), ("a\u{115F}b\u{FFA0}c", "a⟨U+115F⟩b⟨U+FFA0⟩c"), ("a\u{2800}b", "a⟨U+2800⟩b"), ("a\u{FFFC}b", "a⟨U+FFFC⟩b"), ("a\u{34F}b", "a⟨U+034F⟩b"),
            ("a\u{E000}b", "a⟨U+E000⟩b"), ("a\u{10FFFF}b", "a⟨U+10FFFF⟩b"), ("a\u{378}b", "a⟨U+0378⟩b"), ("a\u{FFF9}b", "a⟨U+FFF9⟩b"),
        ])
        func hiddenCharactersBecomeCodes(source: String, expected: String) {
            let revealed = HiddenCharacters.reveal(source)
            #expect(revealed.text == expected)
            #expect(revealed.count == source.unicodeScalars.count - source.unicodeScalars.filter { $0.isASCII && $0.value >= 32 && $0.value < 127 }.count)
        }

        @Test func tagsAreShownOneByOne() {
            // "DROP" written with invisible tags, alone and after a flag.
            let tags = String(String.UnicodeScalarView("DROP".unicodeScalars.compactMap { Unicode.Scalar($0.value + 0xE0000) }))
            #expect(HiddenCharacters.reveal("SELECT 1\(tags)").text == "SELECT 1⟨U+E0044⟩⟨U+E0052⟩⟨U+E004F⟩⟨U+E0050⟩")
            #expect(HiddenCharacters.reveal("'🏴\(tags)\u{E007F}'").count == 5)
        }

        @Test func variationSelectorsStayOnlyOnEmoji() {
            #expect(HiddenCharacters.reveal("'❤\u{FE0F}'").count == 0)
            #expect(HiddenCharacters.reveal("a\u{FE0F}").text == "a⟨U+FE0F⟩")
            #expect(HiddenCharacters.reveal("1\u{FE0F}").text == "1⟨U+FE0F⟩")
            #expect(HiddenCharacters.reveal("❤\u{FE0F}\u{FE0F}").text == "❤\u{FE0F}⟨U+FE0F⟩")
            #expect(HiddenCharacters.reveal("😀\u{E0101}\u{E0102}").text == "😀⟨U+E0101⟩⟨U+E0102⟩")
            #expect(HiddenCharacters.reveal("字\u{FE00}").text == "字⟨U+FE00⟩")
            #expect(HiddenCharacters.reveal("😀\u{FE0E}").text == "😀⟨U+FE0E⟩")
        }

        @Test func joinersStayOnlyInsideOnePicture() {
            #expect(HiddenCharacters.reveal("'👨\u{200D}👩\u{200D}👧'").count == 0)
            // Two pictures with a joiner that nobody can see.
            #expect(HiddenCharacters.reveal("'👍\u{200D}👍'").text == "'👍⟨U+200D⟩👍'")
            #expect(HiddenCharacters.reveal("'👩\u{200D}💻\u{200D}💻'").text == "'👩\u{200D}💻⟨U+200D⟩💻'")
            #expect(HiddenCharacters.reveal("'😀\u{200D}'").text == "'😀⟨U+200D⟩'")
            #expect(HiddenCharacters.reveal("\u{200D}😀").text == "⟨U+200D⟩😀")
        }

        @Test func marksCannotPileUpOrChangePunctuation() {
            #expect(HiddenCharacters.reveal("a" + String(repeating: "\u{301}", count: 50)).count == 46)
            // `=` with a stroke looks like `≠`, and a quote with an accent does not look like a quote.
            #expect(HiddenCharacters.reveal("a =\u{338} b").text == "a =⟨U+0338⟩ b")
            #expect(HiddenCharacters.reveal("'\u{301}").text == "'⟨U+0301⟩")
            #expect(HiddenCharacters.reveal("5\u{301}").count == 1)
            // Struck through, as if it did not count.
            #expect(HiddenCharacters.reveal("D\u{336}R\u{336}O\u{336}P\u{336}").count == 4)
            #expect(HiddenCharacters.reveal("a\u{20DD}").text == "a⟨U+20DD⟩")
            #expect(HiddenCharacters.reveal("\u{301}a\n\u{301}").count == 2)
        }

        @Test func codesInTheSourceCannotBeConfused() {
            #expect(HiddenCharacters.reveal("⟨U+200B⟩").text == "⟨U+27E8⟩U+200B⟩")
            #expect(HiddenCharacters.reveal("⟨\u{200B}").text == "⟨⟨U+200B⟩")
        }

        /// Replacing each code by its character gives back the source, so nothing is lost or invented.
        @Test func theResultCanAlwaysBeUndone() throws {
            var random = SplitMix(seed: 7)
            let interesting: [ClosedRange<UInt32>] = [0...0x7F, 0x20...0x7E, 0x80...0x24F, 0x300...0x36F, 0x590...0x6FF, 0x2000...0x206F, 0x20D0...0x20FF, 0x27E0...0x27EF,
                                                      0xFE00...0xFE0F, 0x1F300...0x1F64F, 0x1F3FB...0x1F3FF, 0xE0000...0xE007F, 0x4E00...0x4E20, 0x200D...0x200D, 0...0x10FFFF]
            for _ in 0..<2000 {
                var scalars = String.UnicodeScalarView()
                for _ in 0..<Int.random(in: 0...24, using: &random) {
                    let range = interesting[Int.random(in: 0..<interesting.count, using: &random)]
                    if let scalar = Unicode.Scalar(UInt32.random(in: range, using: &random)) { scalars.append(scalar) }
                }
                let source = String(scalars)
                let revealed = HiddenCharacters.reveal(source)
                // Scalar by scalar: a character could join a code with a mark after it.
                var undone = String.UnicodeScalarView(), rest = Array(revealed.text.unicodeScalars)[...]
                while let first = rest.first {
                    if first == "⟨", rest.dropFirst().starts(with: "U+".unicodeScalars), let end = rest.firstIndex(of: "⟩"),
                       let value = UInt32(String(String.UnicodeScalarView(rest[(rest.startIndex + 3)..<end])), radix: 16), let scalar = Unicode.Scalar(value) {
                        undone.append(scalar)
                        rest = rest[(end + 1)...]
                    } else {
                        undone.append(first)
                        rest = rest.dropFirst()
                    }
                }
                #expect(Array(undone) == Array(scalars), "\(scalars.map { String($0.value, radix: 16) })")
                let units = Array(revealed.text.utf16), original = Array(source.utf16)
                for replacement in revealed.replacements {
                    #expect(String(decoding: units[replacement.revealed], as: UTF16.self) == HiddenCharacters.code(for: replacement.scalar))
                    #expect(String(decoding: original[replacement.source], as: UTF16.self).unicodeScalars.first == replacement.scalar)
                }
            }
        }

        @Test func hostileFloodsFinishQuickly() {
            let floods = [String(repeating: "👍\u{200D}", count: 40_000), "a" + String(repeating: "\u{301}", count: 200_000), String(repeating: "\u{202E}", count: 200_000),
                          String(repeating: "SELECT 1; ", count: 40_000), (0..<30_000).map { "👍\u{200D}\(UnicodeScalar(0x1F400 + UInt32($0 % 200)).map(String.init) ?? "")" }.joined()]
            for flood in floods {
                let elapsed = ContinuousClock().measure { _ = HiddenCharacters.reveal(flood) }
                #expect(elapsed < .seconds(3))
            }
        }

        // MARK: Prepared statement

        @Test func coloursFollowTheOriginalText() throws {
            // For the server the comment ends at the lone return, so `DROP` is a keyword.
            let statement = StatementText("-- ok\rDROP TABLE a\u{200B}", language: .sql(.postgres))
            let text = statement.revealed.text as NSString
            let color = { (word: String) in statement.spans.first { $0.range.contains(text.range(of: word).location) }?.color }
            #expect(text as String == "-- ok⟨U+000D⟩DROP TABLE a⟨U+200B⟩")
            #expect(color("-- ok") == Palette.textSecondary)
            #expect(color("DROP") == Palette.keyword)
            #expect(color("⟨U+000D⟩") == Palette.warning)
            #expect(color("⟨U+200B⟩") == Palette.warning)
            #expect(zip(statement.spans, statement.spans.dropFirst()).allSatisfy { $0.range.upperBound <= $1.range.lowerBound })
            #expect(statement.lineCount == 1)
            #expect(StatementText("a\nb\r\nc\n", language: .redis).lineCount == 4)
        }

        /// Without the forced direction, `'א' , 'ב'` is drawn with the two texts swapped.
        @Test func piecesAreDrawnInTheOrderInWhichTheyRun() async throws {
            let source = "SELECT 'שלום' , 'עולם' , 12 FROM t"
            let window = OffscreenWindow(StatementView(StatementText(source, language: .sql(.postgres))), size: CGSize(width: 700, height: 100), dark: false)
            let textView = try #require(window.window.contentView?.descendant(NSTextView.self))
            let layout = try #require(textView.layoutManager)
            #expect(textView.string == source)
            func position(_ offset: Int) -> CGFloat { layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: offset)).x }
            let units = Array(source.utf16)
            let positions = units.indices.filter { units[$0] < 0x80 && units[$0] != 0x20 }.map(position)
            #expect(zip(positions, positions.dropFirst()).allSatisfy(<), "\(positions)")
            // The letters inside each text keep their natural direction.
            let first = (source as NSString).range(of: "שלום")
            #expect(position(first.location) > position(first.location + 3))
        }

        @Test func aLongStatementSaysThatThereIsMore() async throws {
            let statement = StatementText((1...300).map { "SELECT \($0);" }.joined(separator: "\n"), language: .sql(.mysql))
            let window = OffscreenWindow(StatementView(statement), size: CGSize(width: 400, height: 200), dark: false)
            try await Task.sleep(for: .milliseconds(80))
            window.window.layoutIfNeeded()
            let textView = try #require(window.window.contentView?.descendant(NSTextView.self))
            #expect(textView.string == statement.revealed.text)
            #expect(textView.frame.height > 300 * 15)
            // The bar with the number of lines takes its place.
            let visible = textView.visibleRect.height
            #expect(visible <= 200 - Metrics.barHeight)
            let short = OffscreenWindow(StatementView(StatementText("SELECT 1", language: .sql(.mysql))), size: CGSize(width: 400, height: 200), dark: false)
            try await Task.sleep(for: .milliseconds(80))
            let shortView = try #require(short.window.contentView?.descendant(NSTextView.self))
            #expect(shortView.visibleRect.height == shortView.frame.height)
        }

        /// The largest message that an agent can send (SEC-4), in one line.
        @Test func anEnormousStatementOpens() async throws {
            let source = "SELECT " + String(repeating: "1, ", count: 1_300_000) + "2"
            let clock = ContinuousClock()
            var statement: StatementText?
            let preparing = clock.measure { statement = StatementText(source, language: .sql(.postgres)) }
            let prepared = try #require(statement)
            let opening = clock.measure { _ = OffscreenWindow(StatementView(prepared), size: CGSize(width: 600, height: 300), dark: false).png() }
            print("4 MB statement: preparing \(preparing), opening \(opening)")
            #expect(preparing + opening < .seconds(30))
        }
}
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
