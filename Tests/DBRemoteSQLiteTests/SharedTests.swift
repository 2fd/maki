import DBCore
import Foundation
import Testing
@testable import DBRemoteSQLite

@Suite struct SharedTests {
    // MARK: JSON

    private func value(_ text: String) throws -> String {
        var reader = JSONReader(Data(text.utf8)), result = ""
        switch try reader.kind() {
        case .string: result = try reader.string()
        case .number: result = try reader.number()
        case .flag: result = String(try reader.flag())
        case .array: result = try reader.byteList().map(String.init).joined(separator: " ")
        case .null, .object: try reader.skip(); result = "skipped"
        }
        try reader.end()
        return result
    }

    @Test(arguments: [
        (#" "a\"\\\/\b\f\n\r\tb" "#, "a\"\\/\u{8}\u{C}\n\r\tb"), (#""\u00e9\ud83e\udd86\u0000""#, "é🦆\0"), (#""\ud83e""#, "\u{FFFD}"), (#""\ud83e\u0041""#, "\u{FFFD}A"), (#""\ud83ex""#, "\u{FFFD}x"),
        ("9223372036854775807", "9223372036854775807"), ("-1.5e-3", "-1.5e-3"), ("true", "true"), ("[0, 255]", "0 255"), ("[]", ""), ("null", "skipped"),
        (#"{"a":[1,{"b":"}]\""}],"c":null}"#, "skipped"),
    ])
    func readsJSON(_ text: String, _ expected: String) throws { #expect(try value(text) == expected) }

    @Test(arguments: ["", " ", "\"", #""\"#, #""\u12"#, #""\u12g4""#, #""\x""#, "[256]", "[1", "[1,", "{", "{]", "[1}", "tru", "nul", "-", "1 2", "{\"a\"", "\"a\" x", "]"])
    func brokenJSONIsAnError(_ text: String) { #expect(throws: JSONReader.Malformed.self) { try value(text) } }

    @Test func aDeepAnswerTakesNoStack() throws {
        let depth = 1_000_000
        #expect(try value(#"{"a":"# + String(repeating: "[", count: depth) + String(repeating: "]", count: depth) + "}") == "skipped")
        #expect(throws: JSONReader.Malformed.self) { try value("{" + String(repeating: "[", count: depth)) }
    }

    // MARK: Numbers of D1

    private func cell(_ json: String) throws -> DBValue {
        var reader = JSONReader(Data(#"[{"results":{"columns":["a"],"rows":[[\#(json)]]},"success":true}]"#.utf8))
        return try D1Result.list(&reader, rowLimit: nil)[0].rows[0][0]
    }

    @Test func tellsWhatD1Rounds() throws {
        #expect(try cell("9007199254740991") == .int(9_007_199_254_740_991))
        #expect(try cell("9007199254740992") == .decimal("≈9007199254740992"))
        #expect(try cell("-9223372036854776000") == .decimal("≈-9223372036854776000"))
        #expect(try cell("9223372036854778000") == .double(9.223372036854778e18))
        #expect(try cell("1e21") == .double(1e21) && cell("0.5") == .double(0.5) && cell("-0") == .int(0))
        #expect(throws: (any Error).self) { try cell(#"{"a":1}"#) }
    }

    @Test func anAnswerWithoutItsColumnsIsAnError() {
        var reader = JSONReader(Data(#"[{"results":{"columns":["a"],"rows":[[1,2]]},"success":true}]"#.utf8))
        #expect(throws: (any Error).self) { try D1Result.list(&reader, rowLimit: nil) }
    }

    // MARK: Statements

    @Test func keepsTheShapeOfADefinition() {
        #expect(D1Statement(writing: "CREATE TABLE t (\r\n  a -- the first\n)").sql == "CREATE TABLE t (\n  a -- the first\n)")
        #expect(D1Statement(writing: "CREATE TABLE t (a /* it's; */ TEXT)").sql == "CREATE TABLE t (a   TEXT)")
        #expect(D1Statement(writing: "CREATE TABLE t (a DEFAULT 'x;y\r\n')").sql == "CREATE TABLE t (a DEFAULT 'x;y\r\n')")
        #expect(D1Statement(writing: "UPDATE t SET a = 'x;y'") == (try? D1Statement(reading: "UPDATE t SET a = 'x;y'")))
        #expect(D1Statement(writing: "UPDATE t SET a = 'x;y'").params == ["x;y"])
        // A view cannot have parameters.
        #expect(D1Statement(writing: "CREATE VIEW v AS SELECT 'x;y'").params.isEmpty)
    }

    @Test func aLongStatementIsSplitInItsValues() throws {
        #expect(try LongStatement.split("INSERT INTO t VALUES (1)") == nil)
        let text = String(repeating: "x", count: 150_000), parts = try #require(try LongStatement.split("INSERT INTO t (\"values\", b) VALUES (1, '\(text)')"))
        #expect(parts.count == 6 && parts.allSatisfy { $0.utf8.count < LongStatement.limit })
        #expect(parts[4] == "INSERT INTO t (\"values\", b) VALUES (1, (SELECT CAST(value AS TEXT) FROM maki_restore_values WHERE id = 0))")
        #expect(throws: DBError.self) { try LongStatement.split("CREATE TABLE t (a DEFAULT '\(text)')") }
    }
}
