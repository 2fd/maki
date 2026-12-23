import DBLanguage
import Foundation
@testable import DBMongo

/// Bytes put together by hand from the grammar of https://bsonspec.org/spec.html, one group for each type. The numbers
/// that are not obvious (doubles, 64-bit integers and decimals) come from a script that does not use this app's code.
///
/// Every document is: int32 size, elements, `00`. Every element is: type, name ended by `00`, value.
enum BSONVectors {
    struct Valid: Sendable {
        let name, hex: String
        let value: MongoDocument
        /// `nil` when Extended JSON cannot say everything that the bytes do.
        let json: String?

        init(_ name: String, _ hex: String, _ value: MongoDocument, json: String?) {
            (self.name, self.hex, self.value, self.json) = (name, hex, value, json)
        }
    }

    struct Named: Sendable {
        let name, hex: String
        init(_ name: String, _ hex: String) { (self.name, self.hex) = (name, hex) }
    }

    private static let id = "65F1A0B2C3D4E5F601234567"
    private static let objectID = MongoObjectID(bytes: Data([0x65, 0xF1, 0xA0, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x01, 0x23, 0x45, 0x67]))!

    static let valid: [Valid] = [
        // Documents.
        Valid("empty document", "05000000 00", [:], json: "{}"),
        Valid("fields keep their order", "13000000 10 6200 01000000 10 6100 02000000 00", ["b": 1, "a": 2], json: #"{"b": 1, "a": 2}"#),
        Valid("repeated name", "13000000 10 6100 01000000 10 6100 02000000 00", MongoDocument([.init(key: "a", value: 1), .init(key: "a", value: 2)]), json: nil),
        Valid("empty name", "0B000000 10 00 05000000 00", ["": 5], json: #"{"": 5}"#),
        Valid("name with a letter of two bytes, a dot and a dollar", "0F000000 10 C3A92E2400 05000000 00", ["é.$": 5], json: #"{"é.$": 5}"#),
        Valid("empty nested document", "0D000000 03 6400 05000000 00 00", ["d": [:]], json: #"{"d": {}}"#),
        Valid("three levels", "18000000 03 6400 10000000 03 6B00 08000000 0A 7A00 00 00 00", ["d": ["k": ["z": .null]]], json: #"{"d": {"k": {"z": null}}}"#),
        // Arrays: documents whose names are 0, 1, 2…
        Valid("empty array", "0D000000 04 6C00 05000000 00 00", ["l": []], json: #"{"l": []}"#),
        Valid("array of two types", "1A000000 04 6C00 12000000 08 3000 01 02 3100 02000000 6100 00 00", ["l": [true, "a"]], json: #"{"l": [true, "a"]}"#),
        Valid("array of eleven", "2F000000 04 6C00 27000000 0A3000 0A3100 0A3200 0A3300 0A3400 0A3500 0A3600 0A3700 0A3800 0A3900 0A313000 00 00",
              ["l": .array(Array(repeating: .null, count: 11))], json: #"{"l": [null,null,null,null,null,null,null,null,null,null,null]}"#),
        // 01, double: sign, 11 bits of exponent and 52 of fraction. 2.75 is 1.375 × 2^1.
        Valid("double 2.75", "10000000 01 7800 0000000000000640 00", ["x": .double(2.75)], json: #"{"x": 2.75}"#),
        Valid("double -0.1", "10000000 01 7800 9A9999999999B9BF 00", ["x": .double(-0.1)], json: #"{"x": {"$numberDouble": "-0.1"}}"#),
        Valid("whole double", "10000000 01 7800 0000000000001440 00", ["x": .double(5)], json: #"{"x": {"$numberDouble": "5.0"}}"#),
        Valid("smallest double", "10000000 01 7800 0100000000000000 00", ["x": .double(5e-324)], json: #"{"x": {"$numberDouble": "5e-324"}}"#),
        Valid("largest double", "10000000 01 7800 FFFFFFFFFFFFEF7F 00", ["x": .double(.greatestFiniteMagnitude)], json: #"{"x": {"$numberDouble": "1.7976931348623157e308"}}"#),
        Valid("infinite double", "10000000 01 7800 000000000000F07F 00", ["x": .double(.infinity)], json: #"{"x": {"$numberDouble": "Infinity"}}"#),
        Valid("negative infinite double", "10000000 01 7800 000000000000F0FF 00", ["x": .double(-.infinity)], json: #"{"x": {"$numberDouble": "-Infinity"}}"#),
        // 02, string: int32 size with the final zero, UTF-8, `00`.
        Valid("empty string", "0D000000 02 7400 01000000 00 00", ["t": ""], json: #"{"t": ""}"#),
        Valid("string", "0F000000 02 7400 03000000 686900 00", ["t": "hi"], json: #"{"t": "hi"}"#),
        Valid("string with letters of 2, 3 and 4 bytes", "16000000 02 7400 0A000000 C3B1E282ACF09D849E00 00", ["t": "ñ€\u{1D11E}"], json: #"{"t": "\u00f1\u20ac\ud834\udd1e"}"#),
        Valid("string with a zero inside", "10000000 02 7400 04000000 78007900 00", ["t": "x\0y"], json: #"{"t": "x\u0000y"}"#),
        // 05, binary: int32 size, subtype, bytes. The old subtype 02 repeats the size inside.
        Valid("empty binary", "0D000000 05 6200 00000000 00 00", ["b": .binary(Data(), subtype: 0)], json: #"{"b": {"$binary": {"base64": "", "subType": "00"}}}"#),
        Valid("binary", "10000000 05 6200 03000000 00 DEAD01 00", ["b": .binary(Data([0xDE, 0xAD, 1]), subtype: 0)], json: #"{"b": {"$binary": {"base64": "3q0B", "subType": "00"}}}"#),
        Valid("old binary", "13000000 05 6200 06000000 02 02000000 CAFE 00", ["b": .binary(Data([0xCA, 0xFE]), subtype: 2)], json: #"{"b": {"$binary": {"base64": "yv4=", "subType": "02"}}}"#),
        Valid("empty old binary", "11000000 05 6200 04000000 02 00000000 00", ["b": .binary(Data(), subtype: 2)], json: #"{"b": {"$binary": {"base64": "", "subType": "02"}}}"#),
        Valid("UUID", "1D000000 05 6200 10000000 04 00112233445566778899AABBCCDDEEFF 00", ["b": .binary(Data((0..<16).map { $0 * 0x11 }), subtype: 4)],
              json: #"{"b": {"$uuid": "00112233-4455-6677-8899-aabbccddeeff"}}"#),
        // Without a value.
        Valid("undefined", "08000000 06 7500 00", ["u": .undefined], json: #"{"u": {"$undefined": true}}"#),
        Valid("null", "08000000 0A 6E00 00", ["n": .null], json: #"{"n": null}"#),
        Valid("smallest key", "08000000 FF 3C00 00", ["<": .minKey], json: #"{"<": {"$minKey": 1}}"#),
        Valid("largest key", "08000000 7F 3E00 00", [">": .maxKey], json: #"{">": {"$maxKey": 1}}"#),
        // 07, ObjectId: 12 bytes. 08, boolean: one byte.
        Valid("ObjectId", "14000000 07 6F00 \(id) 00", ["o": .objectID(objectID)], json: #"{"o": {"$oid": "65f1a0b2c3d4e5f601234567"}}"#),
        Valid("false", "09000000 08 6600 00 00", ["f": false], json: #"{"f": false}"#),
        Valid("true", "09000000 08 6600 01 00", ["f": true], json: #"{"f": true}"#),
        // 09, date: int64 milliseconds.
        Valid("date", "10000000 09 7700 7B5C976B90010000 00", ["w": .date(milliseconds: 1_719_792_000_123)], json: #"{"w": {"$date": "2024-07-01T00:00:00.123Z"}}"#),
        Valid("date before 1970", "10000000 09 7700 24FAFFFFFFFFFFFF 00", ["w": .date(milliseconds: -1500)], json: #"{"w": {"$date": "1969-12-31T23:59:58.500Z"}}"#),
        Valid("date in the year 10000", "10000000 09 7700 00DC1FD277E60000 00", ["w": .date(milliseconds: 253_402_300_800_000)], json: #"{"w": {"$date": {"$numberLong": "253402300800000"}}}"#),
        // 0B, regular expression: two texts ended by `00`.
        Valid("regular expression", "10000000 0B 7200 5E612F2400 696D00 00", ["r": .regex(pattern: "^a/$", options: "im")], json: #"{"r": {"$regularExpression": {"pattern": "^a/$", "options": "im"}}}"#),
        Valid("empty regular expression", "0A000000 0B 7200 00 00 00", ["r": .regex(pattern: "", options: "")], json: #"{"r": {"$regularExpression": {"pattern": "", "options": ""}}}"#),
        // 0C, DBPointer: string and ObjectId. 0D, code. 0E, symbol: strings.
        Valid("DBPointer", "1C000000 0C 7000 04000000 612E6200 \(id) 00", ["p": .dbPointer(namespace: "a.b", id: objectID)],
              json: #"{"p": {"$dbPointer": {"$ref": "a.b", "$id": {"$oid": "65f1a0b2c3d4e5f601234567"}}}}"#),
        Valid("code", "10000000 0D 6A00 04000000 66282900 00", ["j": .javascript("f()")], json: #"{"j": {"$code": "f()"}}"#),
        Valid("symbol", "0F000000 0E 7300 03000000 733100 00", ["s": .symbol("s1")], json: #"{"s": {"$symbol": "s1"}}"#),
        // 0F, code with scope: int32 size of everything, string, document.
        Valid("code with scope", "1E000000 0F 6300 16000000 02000000 6700 0C000000 10 6E00 01000000 00 00", ["c": .javascriptWithScope("g", scope: ["n": 1])],
              json: #"{"c": {"$code": "g", "$scope": {"n": 1}}}"#),
        Valid("empty code with empty scope", "16000000 0F 6300 0E000000 01000000 00 05000000 00 00", ["c": .javascriptWithScope("", scope: [:])], json: #"{"c": {"$code": "", "$scope": {}}}"#),
        // 10, int32. 11, timestamp: increment and then seconds, without sign. 12, int64.
        Valid("negative int32", "0C000000 10 6900 FEFFFFFF 00", ["i": -2], json: #"{"i": -2}"#),
        Valid("largest int32", "0C000000 10 6900 FFFFFF7F 00", ["i": .int32(.max)], json: #"{"i": 2147483647}"#),
        Valid("smallest int32", "0C000000 10 6900 00000080 00", ["i": .int32(.min)], json: #"{"i": -2147483648}"#),
        Valid("timestamp", "10000000 11 7300 07000000 80F18166 00", ["s": .timestamp(seconds: 1_719_792_000, increment: 7)], json: #"{"s": {"$timestamp": {"t": 1719792000, "i": 7}}}"#),
        Valid("largest timestamp", "10000000 11 7300 FFFFFFFF FFFFFFFF 00", ["s": .timestamp(seconds: .max, increment: .max)], json: #"{"s": {"$timestamp": {"t": 4294967295, "i": 4294967295}}}"#),
        Valid("small int64", "10000000 12 6C00 FEFFFFFFFFFFFFFF 00", ["l": .int64(-2)], json: #"{"l": {"$numberLong": "-2"}}"#),
        Valid("int64 that no double can hold", "10000000 12 6C00 0100000000002000 00", ["l": .int64(9_007_199_254_740_993)], json: #"{"l": 9007199254740993}"#),
        Valid("largest int64", "10000000 12 6C00 FFFFFFFFFFFFFF7F 00", ["l": .int64(.max)], json: #"{"l": {"$numberLong": "9223372036854775807"}}"#),
        Valid("smallest int64", "10000000 12 6C00 0000000000000080 00", ["l": .int64(.min)], json: #"{"l": {"$numberLong": "-9223372036854775808"}}"#),
    ]
    // Function, old UUID, MD5, encrypted, compressed column, sensitive, vector, and the ends of the range for applications.
    + [1, 3, 5, 6, 7, 8, 9, 0x80, 0xFF].map { (subtype: UInt8) in
        let hex = (subtype < 16 ? "0" : "") + String(subtype, radix: 16)
        return Valid("binary of subtype \(hex)", "0E000000 05 6200 01000000 \(hex) 5A 00", ["b": .binary(Data([0x5A]), subtype: subtype)],
                     json: #"{"b": {"$binary": {"base64": "Wg==", "subType": "\#(hex)"}}}"#)
    }

    /// They compare different from themselves, or by their sign only, so what matters is that the bytes stay.
    static let onlyBytes: [Named] = [
        Named("not a number", "10000000 01 7800 000000000000F87F 00"), Named("not a number, with a message inside", "10000000 01 7800 CDAB00000000F87F 00"),
        Named("negative zero", "10000000 01 7800 0000000000000080 00"),
    ]

    /// Not how this app writes them, but other programs do.
    static let unusual: [(read: Named, written: String)] = [
        (Named("array whose first name is 7", "14000000 04 6C00 0C000000 10 3700 01000000 00 00"), "14000000 04 6C00 0C000000 10 3000 01000000 00 00"),
        (Named("options out of order", "0E000000 0B 7200 6100 786D6900 00"), "0E000000 0B 7200 6100 696D7800 00"),
    ]

    static let invalid: [Named] = [
        // Documents.
        Named("nothing", ""), Named("half a size", "0500"), Named("size without the rest", "05000000"), Named("size under the minimum", "04000000"),
        Named("size zero", "00000000 00"), Named("negative size", "FFFFFFFF 00"), Named("end that is not zero", "05000000 01"),
        Named("size over the bytes", "06000000 00"), Named("bytes after the end", "05000000 00 00"), Named("unknown type", "08000000 14 6100 00"),
        Named("type over 7F", "08000000 80 6100 00"), Named("name without end", "07000000 0A 61 00"), Named("name that is not UTF-8", "08000000 0A FF00 00"),
        Named("zero between elements", "09000000 0A 6100 00 00"), Named("nested size over its container", "0D000000 03 6400 06000000 00 00"),
        Named("nested size under the minimum", "0D000000 03 6400 04000000 00 00"), Named("nested end that is not zero", "0D000000 03 6400 05000000 01 00"),
        Named("nested size shorter than its elements", "10000000 03 6400 05000000 0A 6100 00 00"), Named("array longer than its document", "0D000000 04 6C00 FF000000 00 00"),
        Named("element of an array cut", "11000000 04 6C00 09000000 10 3000 01 00 00"),
        // Values shorter than their type.
        Named("double of 7 bytes", "0F000000 01 7800 00000000000006 00"), Named("ObjectId of 11 bytes", "13000000 07 6F00 65F1A0B2C3D4E5F6012345 00"),
        Named("boolean without value", "08000000 08 6600 00"), Named("date of 7 bytes", "0F000000 09 7700 7B5C976B900100 00"),
        Named("int32 of 3 bytes", "0B000000 10 6900 010000 00"), Named("timestamp of 7 bytes", "0F000000 11 7300 07000000 80F181 00"),
        Named("int64 of 7 bytes", "0F000000 12 6C00 01000000000000 00"), Named("decimal of 15 bytes", "17000000 13 6400 010000000000000000000000000040 00"),
        // Values that do not exist.
        Named("boolean 2", "09000000 08 6600 02 00"), Named("boolean FF", "09000000 08 6600 FF 00"),
        // Strings, also inside other types.
        Named("string of size zero", "0C000000 02 7400 00000000 00"), Named("string of negative size", "0D000000 02 7400 FFFFFFFF 00 00"),
        Named("string over the document", "0E000000 02 7400 09000000 6100 00"), Named("string that takes the end of the document", "0E000000 02 7400 03000000 6100 00"),
        Named("string without its zero", "0E000000 02 7400 02000000 6162 00"), Named("string shorter than its text", "0F000000 02 7400 02000000 610000 00"),
        Named("string with a lone continuation byte", "0E000000 02 7400 02000000 8000 00"), Named("string with a zero of two bytes", "0F000000 02 7400 03000000 C08000 00"),
        Named("string with half a surrogate pair", "10000000 02 7400 04000000 EDA08000 00"), Named("string with a letter cut", "0F000000 02 7400 03000000 F09F00 00"),
        Named("code of size zero", "0C000000 0D 6A00 00000000 00"), Named("code without its zero", "0E000000 0D 6A00 02000000 6667 00"),
        Named("symbol of size zero", "0C000000 0E 7300 00000000 00"), Named("symbol without its zero", "0E000000 0E 7300 02000000 7331 00"),
        Named("regular expression without options", "0A000000 0B 7200 6100 00"), Named("regular expression without end", "0A000000 0B 7200 6162 00"),
        Named("DBPointer of size zero", "18000000 0C 7000 00000000 \(id) 00"), Named("DBPointer with a short ObjectId", "19000000 0C 7000 02000000 6100 65F1A0B2C3D4E5F6012345 00"),
        // Binary.
        Named("binary of negative size", "0D000000 05 6200 FFFFFFFF 00 00"), Named("binary over the document", "0E000000 05 6200 05000000 00 5A 00"),
        Named("binary without subtype", "0C000000 05 6200 00000000 00"), Named("old binary without its second size", "0F000000 05 6200 02000000 02 CAFE 00"),
        Named("old binary with a longer size inside", "13000000 05 6200 06000000 02 03000000 CAFE 00"),
        Named("old binary with a shorter size inside", "13000000 05 6200 06000000 02 01000000 CAFE 00"),
        Named("old binary with a negative size inside", "13000000 05 6200 06000000 02 FFFFFFFF CAFE 00"),
        // Code with scope: the good one is `16000000 02000000 6700 0C000000 10 6E00 01000000 00`.
        Named("scope of size zero", "1E000000 0F 6300 00000000 02000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope of negative size", "1E000000 0F 6300 FFFFFFFF 02000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope under the minimum", "15000000 0F 6300 0D000000 01000000 00 04000000 00"),
        Named("scope one byte short", "1E000000 0F 6300 15000000 02000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope one byte long", "1E000000 0F 6300 17000000 02000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope over the document", "1E000000 0F 6300 FF000000 02000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope with a longer code", "1E000000 0F 6300 16000000 03000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope with a shorter code", "1E000000 0F 6300 16000000 01000000 6700 0C000000 10 6E00 01000000 00 00"),
        Named("scope with a document inside that is cut", "1E000000 0F 6300 16000000 02000000 6700 0B000000 10 6E00 01000000 00 00"),
    ]
}

/// 13, decimal128: IEEE 754-2008 with the coefficient as a binary integer. From the top: the sign, 14 bits of exponent + 6176,
/// 113 of coefficient. The bytes come from that formula in a script with big integers, and the texts from the rules of
/// General Decimal Arithmetic (http://speleotrove.com/decimal/daconvs.html): an exponent only when it is positive or when
/// the number has more than five zeros after the point.
enum DecimalVectors {
    struct Vector: Sendable {
        let hex, text: String
        init(_ hex: String, _ text: String) { (self.hex, self.text) = (hex, text) }
    }

    private static let nines = String(repeating: "9", count: 34)
    private static let fraction = String(repeating: "9", count: 33)

    /// The bytes give this text, and the text gives these bytes.
    static let exact = [
        Vector("00000000000000000000000000004030", "0"), Vector("000000000000000000000000000040B0", "-0"),
        Vector("00000000000000000000000000003C30", "0.00"), Vector("00000000000000000000000000004630", "0E+3"),
        Vector("07000000000000000000000000004030", "7"), Vector("070000000000000000000000000040B0", "-7"),
        // The same number with another precision.
        Vector("C6070000000000000000000000003C30", "19.90"), Vector("C7000000000000000000000000003E30", "19.9"),
        Vector("190000000000000000000000000038B0", "-0.0025"), Vector("19000000000000000000000000004630", "2.5E+4"),
        // Both sides of the limit between the two ways to write a number.
        Vector("D2040000000000000000000000002E30", "0.000001234"), Vector("D2040000000000000000000000002C30", "1.234E-7"),
        // 2^64: the coefficient goes on in the second word.
        Vector("FFFFFFFFFFFFFFFF0000000000004030", "18446744073709551615"), Vector("00000000000000000100000000004030", "18446744073709551616"),
        // The most digits, and the ends of the range.
        Vector("FFFFFFFF638E8D37C087ADBE09ED4130", nines), Vector("FFFFFFFF638E8D37C087ADBE09EDFF5F", "9.\(fraction)E+6144"),
        Vector("FFFFFFFF638E8D37C087ADBE09EDFFDF", "-9.\(fraction)E+6144"), Vector("01000000000000000000000000000000", "1E-6176"),
        Vector("01000000000000000000000000004200", "1E-6143"), Vector("000000000A5BC138938D44C64D310000", "1.\(String(repeating: "0", count: 33))E-6143"),
        Vector("0100000000000000000000000000FE5F", "1E+6111"), Vector("00000000000000000000000000000000", "0E-6176"), Vector("0000000000000000000000000000FE5F", "0E+6111"),
        Vector("00000000000000000000000000000078", "Infinity"), Vector("000000000000000000000000000000F8", "-Infinity"), Vector("0000000000000000000000000000007C", "NaN"),
    ]

    /// Other bytes for the same text. They stay as they are when a document is saved again.
    static let otherBytes = [
        // The sign, the kind and the message of something that is not a number, and what follows an infinity, mean nothing.
        Vector("000000000000000000000000000000FC", "NaN"), Vector("0000000000000000000000000000007E", "NaN"), Vector("1200000000000000000000000000007C", "NaN"),
        Vector("05000000000000000000000000000078", "Infinity"),
        // 10^34 has 35 digits, so it stands for zero. The exponent stays.
        Vector("00000000648E8D37C087ADBE09ED4130", "0"), Vector("00000000648E8D37C087ADBE09ED3D30", "0.00"),
        // Two ones after the sign: a coefficient of 114 bits, always over 34 digits.
        Vector("0100000000000000000000000000106C", "0"), Vector("000000000000000000000000008011EC", "-0E+3"),
    ]

    /// Other texts for the same bytes.
    static let otherTexts = [
        Vector("07000000000000000000000000004030", "+7"), Vector("07000000000000000000000000004030", "007"), Vector("07000000000000000000000000003E30", ".7"),
        Vector("07000000000000000000000000004030", "7."), Vector("19000000000000000000000000004630", "25e3"), Vector("C6070000000000000000000000003C30", "1990E-2"),
        Vector("00000000000000000000000000000078", "inf"), Vector("000000000000000000000000000000F8", "-INFINITY"), Vector("0000000000000000000000000000007C", "nan"),
        // The largest exponent takes zeros from the coefficient: 10^33 × 10^6111.
        Vector("000000000A5BC138938D44C64D31FE5F", "1E+6144"),
        // A zero past the ends keeps the nearest exponent.
        Vector("00000000000000000000000000000000", "0E-9000"), Vector("0000000000000000000000000000FE5F", "0E+9000"),
        // 35 digits, and an exponent under the smallest, when what is left over are zeros.
        Vector("000000000A5BC138938D44C64D314230", "1\(String(repeating: "0", count: 34))"), Vector("01000000000000000000000000000000", "10E-6177"),
    ]

    /// They would lose digits, or they are not numbers.
    static let refused = [
        "9\(nines)", "0.\(nines)1", "1E+6145", "1E-6177", "15E-6177", "", " 7", "7 ", "+", ".", "E5", "7E", "7E+", "7E5.0", "1,5", "0x10", "--7", "Infinit", "7a", "٧",
    ]
}
