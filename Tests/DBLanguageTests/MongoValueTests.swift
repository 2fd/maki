import DBCore
import DBLanguage
import Foundation
import Testing

private func hex(_ data: Data) -> String { data.map { String(format: "%02X", $0) }.joined() }
private func data(_ hex: String) -> Data {
    let digits = Array(hex)
    return Data(stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...$0 + 1]), radix: 16) })
}

@Suite struct MongoDecimal128Tests {
    /// The bytes were calculated apart, with `bc`, from the format of IEEE 754: the sign, 14 bits of exponent and 113 of coefficient.
    @Test(arguments: [
        ("0", "00000000000000000000000000004030"),
        ("-0", "000000000000000000000000000040B0"),
        ("-0.00", "00000000000000000000000000003CB0"),
        ("7", "07000000000000000000000000004030"),
        ("7.00", "BC020000000000000000000000003C30"),
        ("-0.5", "05000000000000000000000000003EB0"),
        ("0.002026", "EA070000000000000000000000003430"),
        ("0.00202600000", "406E130C000000000000000000002A30"),
        ("0.9876543210987654321098765432109876", "34BBBD5982EBE6BAD42B4780F3E6FD2F"),
        ("9876543210987654321098765432109876", "34BBBD5982EBE6BAD42B4780F3E64130"),
        ("9.876543210987654321098765432109876E-7", "34BBBD5982EBE6BAD42B4780F3E6F12F"),
        ("8E+3", "08000000000000000000000000004630"),
        ("3.050E+4", "EA0B0000000000000000000000004230"),
        ("7E-6176", "07000000000000000000000000000000"),
        ("-7E-6176", "07000000000000000000000000000080"),
        ("9.876543210987654321098765432109876E-6143", "34BBBD5982EBE6BAD42B4780F3E60100"),
        ("3.000000000000000000000000000000000E+6144", "000000001E1144AAB9A8CD52E993FE5F"),
        ("-9.876543210987654321098765432109876E+6144", "34BBBD5982EBE6BAD42B4780F3E6FFDF"),
        ("0E+5000", "00000000000000000000000000005057"),
        ("0E-700", "0000000000000000000000000000C82A"),
        ("Infinity", "00000000000000000000000000000078"),
        ("-Infinity", "000000000000000000000000000000F8"),
        ("NaN", "0000000000000000000000000000007C"),
    ]) func convertsExactlyBothWays(text: String, bytes: String) throws {
        let number = try #require(MongoDecimal128(text))
        #expect(hex(number.bytes) == bytes)
        #expect(MongoDecimal128(bytes: data(bytes))?.description == text)
    }

    @Test(arguments: [
        ("-100E-10", "-1.00E-8"), ("10E-6177", "1E-6176"), ("1E6112", "1.0E+6112"), ("+.5", "0.5"), ("5.", "5"), ("inf", "Infinity"),
        ("0E+99999999999999999999", "0E+6111"), ("0E-7000", "0E-6176"), ("000001", "1"),
        ("1" + String(repeating: "0", count: 40), "1.0000000E+40"),
    ]) func normalizesOtherSpellings(text: String, expected: String) {
        let printed = MongoDecimal128(text)?.description
        // Only trailing zeros may differ, never the value.
        if text.count > 40 { #expect(printed == "1." + String(repeating: "0", count: 33) + "E+40") } else { #expect(printed == expected) }
    }

    @Test(arguments: ["", ".", "E5", "1E", "1E+", "--1", "1.2.3", " 1", "1 ", "0x1", "1E400E", "abc", "Infinit", "1E6145", "1E-6177",
                      "12345678901234567890123456789012345", "1E99999999999999999999"])
    func rejectsBadOrInexactText(text: String) { #expect(MongoDecimal128(text) == nil) }

    @Test func readsAnyBits() {
        // Coefficients over 34 digits stand for zero.
        #expect(MongoDecimal128(bytes: data("0000000000000000000000000000106C"))?.description == "0")
        #expect(MongoDecimal128(bytes: data("DCBA9876543210DEADBEEF00000010EC"))?.description == "-0")
        #expect(MongoDecimal128(bytes: data("FFFFFFFFFFFFFFFFFFFFFFFFFFFF116C"))?.description == "0E+3")
        #expect(MongoDecimal128(bytes: data("1200000000000000000000000000007E"))?.description == "NaN")
        #expect(MongoDecimal128(bytes: Data(repeating: 0, count: 15)) == nil)
        for _ in 0..<2_000 {
            let bytes = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            let text = MongoDecimal128(bytes: bytes)?.description ?? ""
            #expect(MongoDecimal128(text)?.description == text)
        }
    }
}

@Suite struct ExtendedJSONTests {
    /// The canonical and the relaxed form of each type, as the specification of Extended JSON v2 describes them.
    @Test(arguments: [
        (#"{"n":{"$numberInt":"-40961"}}"#, #"{"n":-40961}"#),
        (#"{"n":{"$numberLong":"9007199254740993"}}"#, #"{"n":9007199254740993}"#),
        (#"{"n":{"$numberDouble":"7.0"}}"#, #"{"n":7.0}"#),
        (#"{"n":{"$numberDouble":"-0.0"}}"#, #"{"n":-0.0}"#),
        (#"{"n":{"$numberDouble":"NaN"}}"#, #"{"n":{"$numberDouble":"NaN"}}"#),
        (#"{"price":{"$numberDecimal":"19.90"}}"#, #"{"price":{"$numberDecimal":"19.90"}}"#),
        (#"{"_id":{"$oid":"0123456789abcdef01234567"}}"#, #"{"_id":{"$oid":"0123456789abcdef01234567"}}"#),
        (#"{"at":{"$date":{"$numberLong":"1000000000123"}}}"#, #"{"at":{"$date":"2001-09-09T01:46:40.123Z"}}"#),
        (#"{"at":{"$date":{"$numberLong":"86400000"}}}"#, #"{"at":{"$date":"1970-01-02T00:00:00Z"}}"#),
        (#"{"at":{"$date":{"$numberLong":"-1"}}}"#, #"{"at":{"$date":{"$numberLong":"-1"}}}"#),
        (#"{"at":{"$date":{"$numberLong":"253402300800000"}}}"#, #"{"at":{"$date":{"$numberLong":"253402300800000"}}}"#),
        (#"{"file":{"$binary":{"base64":"AQID/w==","subType":"02"}}}"#, #"{"file":{"$binary":{"base64":"AQID/w==","subType":"02"}}}"#),
        (#"{"op":{"$timestamp":{"t":4294967290,"i":3}}}"#, #"{"op":{"$timestamp":{"t":4294967290,"i":3}}}"#),
        (#"{"like":{"$regularExpression":{"pattern":"^x/\\d+","options":"is"}}}"#, #"{"like":{"$regularExpression":{"pattern":"^x/\\d+","options":"is"}}}"#),
        (#"{"f":{"$code":"return n","$scope":{"n":{"$numberInt":"8"}}}}"#, #"{"f":{"$code":"return n","$scope":{"n":8}}}"#),
        (#"{"user":{"$dbPointer":{"$ref":"shop.users","$id":{"$oid":"0123456789abcdef01234567"}}}}"#,
         #"{"user":{"$dbPointer":{"$ref":"shop.users","$id":{"$oid":"0123456789abcdef01234567"}}}}"#),
        (#"{"a":[{"$minKey":1},{"$maxKey":1},{"$undefined":true},{"$symbol":"s"},{"$code":"c"},null,true]}"#,
         #"{"a":[{"$minKey":1},{"$maxKey":1},{"$undefined":true},{"$symbol":"s"},{"$code":"c"},null,true]}"#),
        (#"{"é\n\u0001\"":"😀"}"#, #"{"é\n\u0001\"":"😀"}"#),
    ]) func convertsBetweenStyles(canonical: String, relaxed: String) throws {
        let document = try MongoDocument(extendedJSON: canonical)
        #expect(document.extendedJSON(.canonical) == canonical)
        #expect(document.extendedJSON(.relaxed) == relaxed)
        #expect(document.extendedJSON() == relaxed)
    }

    @Test func editableStyleKeepsEveryType() throws {
        let document: MongoDocument = [
            "long": .int64(5), "big": .int64(1 << 40), "int": 5, "double": .double(5), "huge": .double(1e300), "tiny": .double(-0.0),
            "date": .date(milliseconds: 1_000_000_000_123), "old": .date(milliseconds: -1), "bytes": .binary(Data([1, 2]), subtype: 128),
            "nested": ["list": [.int64(1), .null, .minKey, .regex(pattern: "a", options: "i")]], "empty": [:], "none": [],
            "stamp": .timestamp(seconds: 1, increment: .max), "text": "line\nbreak",
        ]
        #expect(try MongoDocument(extendedJSON: document.extendedJSON(.editable)) == document)
        #expect(try MongoDocument(extendedJSON: document.extendedJSON(.editable, pretty: true)) == document)
        #expect(try MongoDocument(extendedJSON: document.extendedJSON(.canonical, pretty: true)) == document)
        #expect(try MongoDocument(extendedJSON: document.extendedJSON(.relaxed)) != document)
        #expect(document.extendedJSON(.editable).contains(#""long":{"$numberLong":"5"},"big":1099511627776,"int":5,"double":5.0"#))
    }

    @Test func prettyPrintsWithIndentation() {
        let document: MongoDocument = ["a": 1, "b": [["c": .objectID(MongoObjectID(bytes: Data(repeating: 1, count: 12))!)]], "d": [:]]
        #expect(document.extendedJSON(.relaxed, pretty: true) == """
            {
              "a": 1,
              "b": [
                {
                  "c": { "$oid": "010101010101010101010101" }
                }
              ],
              "d": {}
            }
            """)
    }

    @Test func readsLegacyAndAlternativeForms() throws {
        #expect(try MongoValue(extendedJSON: #"{"$binary":"AQI=","$type":"80"}"#) == .binary(Data([1, 2]), subtype: 128))
        #expect(try MongoValue(extendedJSON: #"{"$date":"2020-02-29T10:00:00+02:00"}"#) == .date(milliseconds: 1_582_963_200_000))
        #expect(try MongoValue(extendedJSON: #"{"$date":5}"#) == .date(milliseconds: 5))
        #expect(try MongoValue(extendedJSON: #"{"$uuid":"00112233-4455-6677-8899-aabbccddeeff"}"#)
            == .binary(data("00112233445566778899AABBCCDDEEFF"), subtype: 4))
        #expect(try MongoValue(extendedJSON: #"{"$regularExpression":{"pattern":"a","options":"xi"}}"#) == .regex(pattern: "a", options: "ix"))
        // Query operators stay documents.
        #expect(try MongoValue(extendedJSON: #"{"$regex":"a","$options":"i"}"#) == ["$regex": "a", "$options": "i"])
        #expect(try MongoValue(extendedJSON: #"{"$type":"int"}"#) == ["$type": "int"])
        #expect(try MongoValue(extendedJSON: "12345678901234567890") == .double(12345678901234567168))
    }

    @Test(arguments: [
        #"{"$oid":"56e1fc72e0c917e9c471416"}"#, #"{"$oid":42}"#, #"{"$oid":"56e1fc72e0c917e9c4714161","x":1}"#, #"{"$numberInt":5}"#,
        #"{"$numberInt":"2147483648"}"#, #"{"$numberLong":"x"}"#, #"{"$numberDouble":"0x1"}"#, #"{"$numberDecimal":"1..2"}"#,
        #"{"$binary":{"base64":"*","subType":"00"}}"#, #"{"$binary":{"base64":"","subType":"000"}}"#, #"{"$date":"yesterday"}"#,
        #"{"$date":"2021-02-29T00:00:00Z"}"#, #"{"$date":"2021-02-01T00:00:00"}"#, #"{"$timestamp":{"t":-1,"i":0}}"#,
        #"{"$regularExpression":{"pattern":"a"}}"#, #"{"$regularExpression":{"pattern":"a","options":"z"}}"#, #"{"$minKey":2}"#,
        #"{"$code":"x","$scope":1}"#, #"{"$undefined":false}"#, #"{"$dbPointer":{"$ref":"a"}}"#,
        #"{"a":1,"a":2}"#, #"{"a\u0000b":1}"#, #"{"a":"\ud800"}"#, #"{"a":"\x"}"#, #"{"a":01}"#, #"{"a":1e999}"#, #"{"a""#, "{", "", "[1 2]", "{a:1}}",
    ]) func rejectsMalformedValues(text: String) {
        #expect(syntaxErrorPosition { _ = try MongoValue(extendedJSON: text) } != nil)
    }

    @Test func limitsDepth() throws {
        let nested = { (depth: Int) in String(repeating: "[", count: depth) + String(repeating: "]", count: depth) }
        #expect(throws: Never.self) { try MongoValue(extendedJSON: nested(100)) }
        #expect(syntaxErrorPosition { _ = try MongoValue(extendedJSON: nested(100_000)) } != nil)
        #expect(syntaxErrorPosition { _ = try MongoValue(extendedJSON: String(repeating: "{a:", count: 100_000)) } != nil)
        #expect(syntaxErrorPosition { _ = try MongoValue(extendedJSON: String(repeating: "ObjectId(", count: 100_000)) } != nil)
    }

    @Test func documentsKeepOrderAndReplaceInPlace() {
        var document: MongoDocument = ["b": 1, "a": 2]
        document["b"] = 3
        document["c"] = 4
        document["a"] = nil
        #expect(document.map(\.key) == ["b", "c"])
        #expect(document["b"] == 3)
        #expect(document["x"] == nil)
        // Different bytes, different keys.
        document.append("é", 1)
        #expect(document["e\u{301}"] == nil)
    }

    @Test func generatedIdentifiersSortByTime() throws {
        let first = MongoObjectID.generate(at: Date(timeIntervalSince1970: 1_000))
        let second = MongoObjectID.generate(at: Date(timeIntervalSince1970: 2_000))
        #expect(first.description.count == 24)
        #expect(first.description < second.description)
        #expect(MongoObjectID(hex: first.description) == first)
        #expect(MongoObjectID(hex: "zz") == nil)
    }
}
