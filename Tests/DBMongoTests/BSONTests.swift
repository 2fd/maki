import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

struct BSONTests {
    @Test(arguments: BSONVectors.valid)
    func everyType(_ vector: BSONVectors.Valid) throws {
        let bytes = try #require([UInt8](hex: vector.hex))
        #expect(try BSONDecoder.document(bytes[...]) == vector.value)
        #expect(try BSONEncoder.encode(vector.value) == bytes)
        if let json = vector.json { #expect(try MongoDocument(extendedJSON: json) == vector.value) }
    }

    @Test(arguments: BSONVectors.onlyBytes)
    func theBytesStay(_ vector: BSONVectors.Named) throws {
        let bytes = try #require([UInt8](hex: vector.hex))
        #expect(try BSONEncoder.encode(BSONDecoder.document(bytes[...])) == bytes)
    }

    @Test(arguments: BSONVectors.unusual)
    func unusualBytes(_ read: BSONVectors.Named, _ written: String) throws {
        let bytes = try #require([UInt8](hex: read.hex))
        #expect(try BSONEncoder.encode(BSONDecoder.document(bytes[...])) == [UInt8](hex: written))
    }

    @Test(arguments: BSONVectors.invalid)
    func invalidBytes(_ vector: BSONVectors.Named) throws {
        let bytes = try #require([UInt8](hex: vector.hex))
        #expect(throws: DBError.self) { try BSONDecoder.document(bytes[...]) }
    }

    /// `{"d": …}` is 24 bytes: 4 + (1+2+16) + 1.
    private func decimal(_ hex: String) throws -> [UInt8] { try #require([UInt8](hex: "18000000 13 6400 \(hex) 00")) }

    @Test(arguments: DecimalVectors.exact + DecimalVectors.otherBytes)
    func readsDecimals(_ vector: DecimalVectors.Vector) throws {
        let bytes = try decimal(vector.hex)
        let document = try BSONDecoder.document(bytes[...])
        guard case .decimal128(let number)? = document["d"] else { Issue.record("not a decimal"); return }
        #expect(number.description == vector.text)
        #expect(try BSONEncoder.encode(document) == bytes)
    }

    @Test(arguments: DecimalVectors.exact + DecimalVectors.otherTexts)
    func writesDecimals(_ vector: DecimalVectors.Vector) throws {
        let number = try #require(MongoDecimal128(vector.text))
        #expect(try BSONEncoder.encode(["d": .decimal128(number)]) == decimal(vector.hex))
        #expect(try MongoDocument(extendedJSON: #"{"d": {"$numberDecimal": "\#(vector.text)"}}"#) == ["d": .decimal128(number)])
    }

    @Test(arguments: DecimalVectors.refused)
    func refusesDecimals(_ text: String) { #expect(MongoDecimal128(text) == nil) }

    /// Any damage gives an error or another document, never a crash.
    @Test func survivesDamage() throws {
        let vectors = BSONVectors.valid.map(\.hex) + BSONVectors.invalid.map(\.hex)
        let sources = vectors.compactMap { [UInt8](hex: $0) }.filter { $0.count > 8 }
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<20_000 {
            var bytes = sources[Int.random(in: 0..<sources.count, using: &generator)]
            for _ in 0..<Int.random(in: 1...3, using: &generator) {
                let index = Int.random(in: 0..<bytes.count, using: &generator)
                bytes[index] = [0, 1, 0x7F, 0x80, 0xFF, UInt8.random(in: .min ... .max, using: &generator)].randomElement(using: &generator) ?? 0
            }
            if Bool.random(using: &generator) { bytes.removeLast(Int.random(in: 0..<bytes.count, using: &generator)) }
            if let document = try? BSONDecoder.document(bytes[...]) { _ = try BSONEncoder.encode(document) }
        }
    }

    @Test func deepNestingIsAnError() throws {
        let levels = 10_000
        // Every level is a document with one field without a name.
        var bytes: [UInt8] = []
        for level in 0..<levels {
            let size = UInt32(5 + 2 * (levels - 1 - level) + 5 * (levels - 1 - level))
            bytes += withUnsafeBytes(of: size.littleEndian) { Array($0) }
            if level < levels - 1 { bytes += [0x03, 0] }
        }
        bytes += [UInt8](repeating: 0, count: levels)
        #expect(throws: DBError.protocolViolation("The server sent malformed BSON: too many nested levels.")) { try BSONDecoder.document(bytes[...]) }

        var value: MongoValue = 1
        for _ in 0..<300 { value = ["a": value] }
        #expect(throws: DBError.self) { try BSONEncoder.encode(["a": value]) }
    }

    /// 2 bytes for each value would become about 50 in memory.
    @Test func capsTheNumberOfValues() throws {
        let count = 8_000_001
        var bytes = withUnsafeBytes(of: UInt32(5 + 2 * count).littleEndian) { Array($0) }
        bytes += [UInt8](unsafeUninitializedCapacity: 2 * count + 1) { buffer, size in
            for index in 0..<count { (buffer[2 * index], buffer[2 * index + 1]) = (0x0A, 0) }
            buffer[2 * count] = 0
            size = 2 * count + 1
        }
        #expect(throws: DBError.protocolViolation("The server sent too many values in one message.")) { try BSONDecoder.document(bytes[...]) }
    }

    @Test func zeroBytesCannotSplitAName() {
        #expect(throws: DBError.self) { try BSONEncoder.encode(["a\0b": 1]) }
        #expect(throws: DBError.self) { try BSONEncoder.encode(["a": .regex(pattern: "x\0y", options: "")]) }
        #expect(throws: DBError.self) { try BSONEncoder.encode(["a": .regex(pattern: "x", options: "i\0")]) }
    }

    @Test(arguments: [
        (0, "1970-01-01T00:00:00Z"), (1_719_792_000_123, "2024-07-01T00:00:00.123Z"), (-14_182_940_000, "1969-07-20T20:17:40Z"),
        (-1, "1969-12-31T23:59:59.999Z"), (253_402_300_799_999, "9999-12-31T23:59:59.999Z"), (-62_135_596_800_000, "0001-01-01T00:00:00Z"),
        (951_782_400_000, "2000-02-29T00:00:00Z"), (-2_203_891_200_000, "1900-03-01T00:00:00Z"),
    ])
    func dates(milliseconds: Int64, text: String) {
        #expect(BSONDate.text(milliseconds: milliseconds) == text)
    }

    @Test func datesBeyondTheCalendarHaveNoText() {
        for milliseconds in [Int64.min, .max, 253_402_300_800_000] { #expect(BSONDate.text(milliseconds: milliseconds) == nil) }
    }
}

extension BSONVectors.Valid: CustomTestStringConvertible { var testDescription: String { name } }
extension BSONVectors.Named: CustomTestStringConvertible { var testDescription: String { name } }
extension DecimalVectors.Vector: CustomTestStringConvertible { var testDescription: String { text } }

extension [UInt8] {
    /// Spaces only help to read it.
    init?(hex: String) {
        let digits = hex.utf8.filter { $0 != 0x20 }
        guard digits.count.isMultiple(of: 2) else { return nil }
        self = []
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else { return nil }
            append(byte)
        }
    }
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    // SplitMix64.
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ value >> 30) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ value >> 27) &* 0x94D0_49BB_1331_11EB
        return value ^ value >> 31
    }
}
