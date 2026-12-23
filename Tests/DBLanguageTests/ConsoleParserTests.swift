import DBCore
import DBLanguage
import Foundation
import Testing

@Suite struct RedisCommandParserTests {
    private func arguments(_ text: String) throws -> [[String]] {
        try RedisCommandParser.parse(text).map { $0.arguments.map { String(decoding: $0, as: UTF8.self) } }
    }

    @Test func splitsLinesAndArguments() throws {
        #expect(try arguments("SET a  1\r\n\n\tGET a \n") == [["SET", "a", "1"], ["GET", "a"]])
        #expect(try arguments("") == [])
        // There are no comments.
        #expect(try arguments("GET a # b") == [["GET", "a", "#", "b"]])
    }

    @Test func followsRedisCLIQuoting() throws {
        #expect(try arguments(#"SET "a b" "x\n\t\"\\\q""#) == [["SET", "a b", "x\n\t\"\\q"]])
        #expect(try arguments(#"SET 'a\nb' 'it\'s'"#) == [["SET", #"a\nb"#, "it's"]])
        #expect(try arguments(#"SET k"e y" """#) == [["SET", "ke y", ""]])
        #expect(try arguments(#"GET a\nb"#) == [["GET", #"a\nb"#]])
        #expect(try arguments("SET ñ \"😀\\é\"") == [["SET", "ñ", "😀é"]])
    }

    @Test func hexEscapesAreRawBytes() throws {
        let command = try #require(try RedisCommandParser.parse(#"SET k "\x00\xFFa\xZZ""#).first)
        #expect(command.arguments[2] == Data([0x00, 0xFF, 0x61]) + Data("xZZ".utf8))
        #expect(command.name == "SET")
    }

    @Test func reportsPositions() {
        #expect(syntaxErrorPosition { _ = try RedisCommandParser.parse("GET a\nSET \"b") } == 10)
        #expect(syntaxErrorPosition { _ = try RedisCommandParser.parse("SET \"b\"c") } == 6)
        #expect(syntaxErrorPosition { _ = try RedisCommandParser.parse("SET 'b\\") } == 4)
        #expect(syntaxErrorPosition { _ = try RedisCommandParser.parse("SET 'a\nb'") } == 4)
    }

    @Test func keywordsAreComparableAndNeverImitated() throws {
        let command = try #require(try RedisCommandParser.parse("config get maxmemory").first)
        #expect(command.name == "CONFIG")
        #expect(command.keyword(at: 1) == "GET")
        #expect(command.keyword(at: 9) == nil)
        #expect(try RedisCommandParser.parse("\u{212A}EYS *").first?.name != "KEYS")
        #expect(command.range == 0..<20)
    }
}

@Suite struct MemcachedCommandParserTests {
    private func parse(_ text: String) throws -> MemcachedCommand { try #require(try MemcachedCommandParser.parse(text).first) }
    private func wire(_ text: String) throws -> String { String(decoding: try parse(text).wireData, as: UTF8.self) }

    @Test(arguments: [
        ("get a b", "get a b\r\n"),
        ("GETS a", "gets a\r\n"),
        ("gat 60 a", "gat 60 a\r\n"),
        ("gats -1 a", "gats -1 a\r\n"),
        ("delete a", "delete a\r\n"),
        ("incr a 5", "incr a 5\r\n"),
        ("decr a 18446744073709551615", "decr a 18446744073709551615\r\n"),
        ("touch a 0", "touch a 0\r\n"),
        ("flush_all", "flush_all\r\n"),
        ("flush_all 10", "flush_all 10\r\n"),
        ("stats", "stats\r\n"),
        ("stats cachedump 1 10", "stats cachedump 1 10\r\n"),
        ("version", "version\r\n"),
        ("verbosity 1", "verbosity 1\r\n"),
        ("lru_crawler metadump all", "lru_crawler metadump all\r\n"),
        ("lru_crawler metadump 1,2,3", "lru_crawler metadump 1,2,3\r\n"),
        ("mg a v t T30", "mg a v t T30\r\n"),
        ("mn", "mn\r\n"),
        ("me a", "me a\r\n"),
        ("md a I T30", "md a I T30\r\n"),
        ("ma a N0 D2 MI", "ma a N0 D2 MI\r\n"),
        (#"ms a T60 "x y""#, "ms a 3 T60\r\nx y\r\n"),
        (#"ms a 3 T60 "x y""#, "ms a 3 T60\r\nx y\r\n"),
        (#"set a 5 60 "hé""#, "set a 5 60 3\r\nhé\r\n"),
        (#"set a 5 60 3 'hé'"#, "set a 5 60 3\r\nhé\r\n"),
        (#"set a 0 0 """#, "set a 0 0 0\r\n\r\n"),
        (#"cas a 0 0 77 "x""#, "cas a 0 0 1 77\r\nx\r\n"),
        (#"cas a 0 0 1 77 "x""#, "cas a 0 0 1 77\r\nx\r\n"),
        (#"append a 0 0 "\r\nget b\r\n""#, "append a 0 0 9\r\n\r\nget b\r\n\r\n"),
    ]) func writesTheExactRequest(text: String, expected: String) throws {
        #expect(try wire(text) == expected)
    }

    @Test func returnsTypedValues() throws {
        #expect(try parse("gets a b") == .get(keys: [Data("a".utf8), Data("b".utf8)], withCAS: true))
        #expect(try parse(#"replace k 1 2 "\x00\xff""#)
            == .store(MemcachedStorage(verb: .replace, key: Data("k".utf8), flags: 1, expiration: 2, value: Data([0, 255]))))
        #expect(try parse("stats reset") == .stats(arguments: ["reset"]))
        #expect(try MemcachedCommandParser.parse("version\n\nstats").count == 2)
    }

    @Test(arguments: [
        ("", nil), ("get", 3), ("get \"a b\"", 4), ("get \"a\\r\\nflush_all\"", 4), ("get \"\"", 4), ("get a\u{7F}", 4),
        ("flush", 0), ("shutdown", 0), ("set a 0 0 5", 11), ("set a 0 0 5\nhello", 11), ("set a 0 0 4 \"x\"", 10), ("set a 0 0 -1 \"x\"", 10),
        ("set a x 0 \"x\"", 6), ("incr a -1", 7), ("delete a noreply", 9), ("get a\nversion now", 14), ("mg a q", 5), ("mg a 5", 5),
        ("lru_crawler disable", 12), ("lru_crawler metadump \"1 2\"", 21), ("lru_crawler metadump x", 21), ("stats \"a\\nb\"", 6),
        ("verbosity", 9), ("touch a 99999999999999999999", 8), ("\"get\" a", 0),
    ] as [(String, Int?)]) func rejectsInvalidCommands(text: String, position: Int?) throws {
        if text.isEmpty {
            #expect(try MemcachedCommandParser.parse(text).isEmpty)
        } else {
            #expect(syntaxErrorPosition { _ = try MemcachedCommandParser.parse(text) } == position)
        }
    }

    @Test func limitsKeyLength() throws {
        let longest = String(repeating: "k", count: 250)
        #expect(try wire("get \(longest)") == "get \(longest)\r\n")
        #expect(syntaxErrorPosition { _ = try MemcachedCommandParser.parse("get \(longest)k") } == 4)
        // Bytes, not characters.
        #expect(syntaxErrorPosition { _ = try MemcachedCommandParser.parse("get " + String(repeating: "ñ", count: 126)) } == 4)
    }

    /// The policy and the driver share this list (RO-5).
    @Test(arguments: [
        "get a b", "gets a", "version", "lru_crawler metadump all", "stats", "stats settings", "stats items", "stats slabs", "stats sizes", "stats conns",
        "stats extstore", "stats cachedump 1 10", "stats detail dump", "mn", "me a", "me YQ== b", "mg a", "mg YQ== b c f h k l s t u v", "mg a Ox C5 P1 L2 P L",
    ]) func knowsWhatReads(text: String) throws {
        #expect(try parse(text).isReadOnly)
    }

    @Test(arguments: [
        "gat 60 a", "gats 60 a", "set a 0 0 'x'", "add a 0 0 'x'", "replace a 0 0 'x'", "append a 0 0 'x'", "prepend a 0 0 'x'", "cas a 0 0 1 'x'", "delete a",
        "incr a 1", "decr a 1", "touch a 0", "flush_all", "flush_all 10", "verbosity 1", "stats reset", "stats RESET", "stats detail", "stats detail on",
        "stats detail off", "stats detail dump x", "stats sizes_enable", "stats sizes_disable", "stats settings x", "stats threads", "ms a 'x'", "md a",
        "ma a", "me a x", "me a b1", "mg a v T30", "mg a N30", "mg a R30", "mg a E5", "mg a z", "mg a v1", "mg a é",
    ]) func knowsWhatMayWrite(text: String) throws {
        // Some are not even commands.
        let command = try? parse(text)
        #expect(command?.isReadOnly != true)
    }
}
