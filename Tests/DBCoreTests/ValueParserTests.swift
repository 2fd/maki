import DBCore
import Foundation
import Testing

@Suite("Value parser")
struct ValueParserTests {
    private func parse(_ text: String, _ kind: ValueKind, _ typeName: String = "", nullable: Bool = true, values: [String] = []) throws -> DBValue {
        try ValueParser.parse(text, for: ColumnInfo(name: "c", typeName: typeName, kind: kind, isNullable: nullable, enumValues: values), dialect: .postgres)
    }

    @Test func text() throws {
        #expect(try parse(" as typed ", .text) == .text(" as typed "))
        #expect(try parse("", .text) == .text(""))
        #expect(try parse("NULL", .text) == .text("NULL"))
        #expect(try parse("ñandú", .text, "varchar(5)") == .text("ñandú"))
        #expect(throws: DBError.syntax(message: "The text has 6 characters and the limit is 5.", position: nil)) { try parse("ñandú!", .text, "character varying(5)") }
        #expect(throws: DBError.self) { try parse("a\0", .text) }
    }

    @Test(arguments: [
        ("42", "int8", DBValue.int(42)), (" -7 ", "integer", .int(-7)), ("+7", "", .int(7)), ("127", "tinyint(4)", .int(127)), ("-128", "tinyint", .int(-128)),
        ("255", "tinyint(3) unsigned", .int(255)), ("9223372036854775807", "bigint", .int(.max)), ("-9223372036854775808", "int8", .int(.min)),
        ("18446744073709551615", "bigint(20) unsigned", .uint(.max)), ("16777215", "mediumint unsigned", .int(16_777_215)), ("4294967295", "oid", .int(4_294_967_295)),
    ])
    func integers(_ text: String, _ typeName: String, _ value: DBValue) throws {
        #expect(try parse(text, .integer, typeName) == value)
    }

    @Test(arguments: [
        ("1.5", "int4"), ("abc", "int4"), ("", "int4"), ("1,000", "int4"), ("1e3", "int4"), ("٣", "int4"), ("128", "tinyint"), ("-1", "int unsigned"), ("32768", "int2"),
        ("2147483648", "integer"), ("9223372036854775808", "bigint"), ("18446744073709551616", "bigint unsigned"), ("99999999999999999999999", ""), ("-", ""), ("+", ""),
    ])
    func invalidIntegers(_ text: String, _ typeName: String) {
        #expect(throws: DBError.self) { try parse(text, .integer, typeName) }
    }

    @Test func rangeErrorsNameTheLimits() {
        #expect(throws: DBError.syntax(message: "300 is out of range. This column takes -128 to 127.", position: nil)) { try parse("300", .integer, "tinyint") }
    }

    @Test func decimalsKeepEveryDigit() throws {
        #expect(try parse("0.1000000000000000000000001", .decimal, "numeric(40,30)") == .decimal("0.1000000000000000000000001"))
        #expect(try parse("NaN", .decimal, "numeric") == .decimal("NaN"))
        for text in ["", "1,5", "abc", "1.2.3", "1e", "0x1"] { #expect(throws: DBError.self) { try parse(text, .decimal, "numeric") } }
        #expect(throws: DBError.self) { try parse("NaN", .decimal, "decimal(10,2)") }
    }

    @Test func booleans() throws {
        for text in ["true", "T", " yes ", "1", "ON"] { #expect(try parse(text, .boolean) == .bool(true)) }
        for text in ["false", "f", "No", "0", "off"] { #expect(try parse(text, .boolean) == .bool(false)) }
        for text in ["", "2", "verdadero"] { #expect(throws: DBError.self) { try parse(text, .boolean) } }
    }

    @Test func temporal() throws {
        for (text, type) in [("2026-02-28", "date"), ("2024-02-29", "date"), ("2026-03-31 14:30:00.123456+02", "timestamptz"), ("2026-03-31T14:30:00Z", "timestamptz"),
                             ("0000-00-00", "date"), ("now", "timestamp"), ("infinity", "date"), ("14:30", "time"), ("-838:59:59", "time"), ("1 year 2 mons", "interval"),
                             ("Mar 31 2026", "date"), ("2026", "year"), ("0044-03-15 BC", "date")] {
            #expect(try parse(text, .temporal, type) == .temporal(text))
        }
        for text in ["2026-02-29", "2026-13-01", "2026-04-31", "2026-01-01 25:00", "2026-01-01 10:75", "soon", ""] {
            #expect(throws: DBError.self) { try parse(text, .temporal, "timestamp") }
        }
    }

    @Test func json() throws {
        #expect(try parse(" {\"a\": [1, 2.50, \"x\"]}\n", .json) == .json("{\"a\": [1, 2.50, \"x\"]}"))
        #expect(try parse("12345678901234567890", .json) == .json("12345678901234567890"))
        for text in ["", "{", "{a: 1}", "{'a': 1}", "[1,]", "[1 2]", "{\"a\":1,}", "01", "1.", ".5", "nul", "\"\\x\"", "\"a\nb\"", "[1]]", "{\"a\"}", "\"\\u12g4\"", "NaN", "]", ","] {
            #expect(throws: DBError.self, "\(text)") { try parse(text, .json) }
        }
        #expect(throws: DBError.syntax(message: "The JSON is not valid (line 2, character 6).", position: nil)) { try parse("{\n\"a\": x}", .json) }
    }

    @Test func deepJSONDoesNotCrash() throws {
        let deep = String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000)
        #expect(try parse(deep, .json) == .json(deep))
        #expect(throws: DBError.self) { try parse(String(repeating: "[", count: 200_000), .json) }
    }

    @Test func binary() throws {
        #expect(try parse("0x00fF", .binary) == .bytes(Data([0, 255])))
        #expect(try parse("\\x1f8b", .binary) == .bytes(Data([0x1F, 0x8B])))
        #expect(try parse("0x", .binary) == .bytes(Data()))
        for text in ["", "hello", "0x1", "0xzz", "1f8b"] { #expect(throws: DBError.self) { try parse(text, .binary) } }
        // What a cell shows can be typed back.
        #expect(try parse(DBValue.bytes(Data([1, 2])).displayText ?? "", .binary) == .bytes(Data([1, 2])))
    }

    @Test func bits() throws {
        #expect(try parse("101", .other, "bit(3)") == .text("101"))
        for text in ["", "5", "0b1"] { #expect(throws: DBError.self) { try parse(text, .other, "bit(8)") } }
    }

    @Test func uuids() throws {
        let value = DBValue.text("6f9619ff-8b86-d011-b42d-00c04fc964ff")
        for text in ["6F9619FF-8B86-D011-B42D-00C04FC964FF", "{6f9619ff-8b86-d011-b42d-00c04fc964ff}", "6f9619ff8b86d011b42d00c04fc964ff"] {
            #expect(try parse(text, .uuid) == value)
        }
        for text in ["", "6f9619ff", "zf9619ff-8b86-d011-b42d-00c04fc964ff"] { #expect(throws: DBError.self) { try parse(text, .uuid) } }
    }

    @Test func enumerations() throws {
        #expect(try parse("ok", .enumeration, "mood", values: ["ok", "sad"]) == .text("ok"))
        #expect(try parse("whatever", .enumeration) == .text("whatever"))
        #expect(try parse("a,c", .enumeration, "set('a','b','c')", values: ["a", "b", "c"]) == .text("a,c"))
        #expect(throws: DBError.syntax(message: "“OK” is not one of: ok, sad.", position: nil)) { try parse("OK", .enumeration, "mood", values: ["ok", "sad"]) }
        #expect(throws: DBError.self) { try parse("a,z", .enumeration, "set('a','b')", values: ["a", "b"]) }
    }

    @Test func arrays() throws {
        for text in ["{}", "{1,2}", "{{1,2},{3,4}}", #"{"a}b","c\"}"}"#, "[0:1]={1,2}"] { #expect(try parse(text, .array) == .text(text)) }
        for text in ["", "1,2", "[1,2]", "{1,2", "{1}}", "{1}{2}", "}{", "=", "]={}"] { #expect(throws: DBError.self, "\(text)") { try parse(text, .array) } }
    }

    @Test func emptyTextSuggestsNULLOnlyWhenAllowed() {
        let nullable = #expect(throws: DBError.self) { try parse("", .integer) }
        let required = #expect(throws: DBError.self) { try parse("", .integer, nullable: false) }
        #expect(nullable?.localizedDescription.contains("NULL") == true)
        #expect(required?.localizedDescription.contains("NULL") == false)
    }
}
