import AppKit
import DBCore
import Foundation
import Testing
@testable import DBDesign

extension WindowTests {
    @MainActor @Suite
    struct ValueTests {
        // MARK: JSON

        @Test func keepsNumbersOrderAndRepeatedKeys() throws {
            let outline = try #require(JSONOutline(#"{"b": 1.000000000000000000001, "a": [true, null, "x"], "b": {}, "c": []}"#))
            #expect(outline.prettyPrinted() == """
                {
                  "b": 1.000000000000000000001,
                  "a": [
                    true,
                    null,
                    "x"
                  ],
                  "b": {},
                  "c": []
                }
                """)
            #expect(outline.nodes.map(\.kind) == [.object, .number, .array, .bool, .null, .string, .object, .array])
            #expect(outline.nodes.map(\.depth) == [0, 1, 1, 2, 2, 2, 1, 1])
            #expect(outline.nodes[2].childCount == 3 && outline.nodes[2].end == 6)
            #expect(outline.nodes[0].end == outline.nodes.count)
            #expect(outline.text(of: outline.nodes[2].source) == #"[true, null, "x"]"#)
        }

        @Test(arguments: [#""text""#, "12", "-0.5e+10", "true", " null ", "[]", "{}", "[[],[]]", #"{"a":{"b":[1,{"c":2}]}}"#])
        func formattingTwiceChangesNothing(_ text: String) throws {
            let pretty = try #require(JSONOutline(text)).prettyPrinted()
            #expect(try #require(JSONOutline(pretty)).prettyPrinted() == pretty)
            let same = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) as? NSObject
            #expect(try JSONSerialization.jsonObject(with: Data(pretty.utf8), options: .fragmentsAllowed) as? NSObject == same)
        }

        @Test(arguments: ["", " ", "{", "}", "[1,]", "[,1]", #"{"a"}"#, #"{"a":}"#, #"{"a":1,}"#, "{1:2}", "[1 2]", "01", "1.", ".5", "+1", "1e", "-", "tru", "nul", #""abc"#, "\"a\nb\"", "[1]]", "[1}", "{} {}", #"{"a":1 "b":2}"#, "\"\\"])
        func rejectsWhatIsNotJSON(_ text: String) { #expect(JSONOutline(text) == nil) }

        @Test func deepAndHugeDocumentsAreSafe() throws {
            let deep = String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000)
            let outline = try #require(JSONOutline(deep))
            #expect(outline.nodes.count == 200_000)
            #expect(outline.prettyPrinted().utf8.count < 200_000 * 140)
            #expect(JSONOutline(String(repeating: "[", count: 200_000)) == nil)
            #expect(JSONOutline("[" + String(repeating: "0,", count: JSONOutline.maximumNodes) + "0]") == nil)
        }

        @Test func resolvesEscapes() {
            func decode(_ text: String, limit: Int = .max) -> String { JSONString.decode(Array(text.utf8)[...], limit: limit) }
            #expect(decode(#"a\n\t\"\\\/ \u00f1 \ud83d\ude00 ñ😀"#) == "a\n\t\"\\/ ñ 😀 ñ😀")
            #expect(decode(#"\ud83d x \q \u12"#) == "\u{FFFD} x \u{FFFD} \u{FFFD}")
            #expect(decode("abcdef", limit: 3) == "abc…")
            #expect(decode("abc", limit: 3) == "abc")
            #expect(decode(String(repeating: "x", count: 1_000_000), limit: 10) == "xxxxxxxxxx…")
        }

        // MARK: Bytes

        @Test func dumpsBytes() {
            let dump = HexDump(data: Data((0..<20).map { UInt8($0 + 60) }), bytesPerRow: 16)
            #expect(dump.rowCount == 2)
            #expect(dump.row(0) == .init(offset: "00000000", hex: "3c 3d 3e 3f 40 41 42 43  44 45 46 47 48 49 4a 4b", characters: "<=>?@ABCDEFGHIJK"))
            #expect(dump.row(1) == .init(offset: "00000010", hex: "4c 4d 4e 4f" + String(repeating: " ", count: 37), characters: "LMNO"))
            #expect(dump.row(2) == nil && dump.row(-1) == nil)
            #expect(HexDump(data: Data([0, 10, 127, 200]), bytesPerRow: 4).row(0)?.characters == "····")
            #expect(HexDump(data: Data(), bytesPerRow: 16).rowCount == 0)
            // A slice does not start at index 0.
            #expect(HexDump(data: Data([1, 2, 3, 4, 5]).dropFirst(3), bytesPerRow: 4).row(0)?.hex == "04 05      ")
            #expect(HexDump.bytesPerRow(fitting: 80) == 16 && HexDump.bytesPerRow(fitting: 50) == 8 && HexDump.bytesPerRow(fitting: 5) == 4)
        }

        // MARK: Faces

        @Test func offersTheWaysToReadAValue() {
            #expect(ValueContent(.json(#"{"a": 1}"#)).faces == [.tree, .formatted, .text])
            #expect(ValueContent(.text(#" [1, 2]"#)).faces == [.tree, .formatted, .text])
            #expect(ValueContent(.text("{not json")).faces == [.text])
            #expect(ValueContent(.int(5)).faces == [.text])
            #expect(ValueContent(.bytes(Data([0xFF, 0x00]))).faces == [.hex])
            #expect(ValueContent(.bytes(Data("hello\n".utf8))).faces == [.text, .hex])
            #expect(ValueContent(.bytes(Data(#"{"a":1}"#.utf8))).faces == [.tree, .formatted, .text, .hex])
            #expect(ValueContent(.bytes(Data("a\u{0}b".utf8))).faces == [.hex])
            #expect(ValueContent(.bytes(Data())).faces == [.hex])
        }

        @Test func aCutTextSaysSo() {
            #expect(ValueContent(.text("short")).notice == nil)
            let long = ValueContent(.text(String(repeating: "long line\n", count: 300_000)))
            #expect(long.notice != nil)
            #expect(long.size == "\(3_000_000.formatted()) characters")
        }

        // MARK: Long lines

        @Test func veryLongLinesAreBrokenWithoutChangingTheText() {
            #expect(LaidOutText("short\nlines").softBreaks.isEmpty)
            for source in [String(repeating: "x", count: 50_000), String(repeating: "ñ😀 ", count: 10_000), "a" + String(repeating: "\u{301}", count: 20_000),
                           "first\n" + String(repeating: "y", count: 9000) + "\nlast"] {
                let laidOut = LaidOutText(source)
                #expect(!laidOut.softBreaks.isEmpty)
                let units = Array(laidOut.text.utf16), added = Set(laidOut.softBreaks)
                #expect(units.indices.filter { !added.contains($0) }.map { units[$0] } == Array(source.utf16))
                #expect(laidOut.text.split(separator: "\n").allSatisfy { $0.utf16.count <= LaidOutText.maximumLine + 66 })
                // Every offset still points to the same character.
                let original = Array(source.utf16)
                let offsets = laidOut.offsets(of: original.indices)
                #expect(original.indices.allSatisfy { units[offsets[$0]] == original[$0] })
                #expect(LineIndex(units, softBreaks: laidOut.softBreaks).count == LineIndex(original).count)
            }
        }

        @Test func copyingLeavesOutTheAddedBreaks() async throws {
            let source = "one\n" + String(repeating: "x", count: 9000) + "\ntwo"
            let window = OffscreenWindow(ValueViewer(.text(source)), size: CGSize(width: 400, height: 300), dark: false)
            let textView = try #require(window.window.contentView?.descendant(CodeTextView.self))
            #expect(textView.string != source)
            textView.selectAll(nil)
            #expect(textView.selectedText == source)
            textView.setSelectedRange(NSRange(location: 4000, length: 10))
            #expect(textView.selectedText == String(repeating: "x", count: 9))
        }

        @Test func countsLines() {
            func starts(_ text: String) -> [Int] { LineIndex(text.utf16).starts }
            #expect(starts("") == [0])
            #expect(starts("a\nb") == [0, 2])
            #expect(starts("a\r\nb\rc\n") == [0, 3, 5, 7])
            #expect(starts("\u{2028}\u{85}") == [0, 1, 2])
            let index = LineIndex("ab\ncd\n".utf16)
            #expect([0, 2, 3, 5, 6, 99].map(index.line) == [0, 0, 1, 1, 2, 2])
        }
}
}
