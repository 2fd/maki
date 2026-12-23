import Foundation

/// Builds messages by hand from “Message Formats” in the PostgreSQL documentation. It shares nothing with the module under test.
/// https://www.postgresql.org/docs/current/protocol-message-formats.html
struct Bytes: Sendable {
    var data = Data()

    func byte(_ character: Character) -> Bytes { raw(Data(String(character).utf8)) }
    func int8(_ value: UInt8) -> Bytes { raw(Data([value])) }
    func int16(_ value: Int) -> Bytes { raw(Data([UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])) }
    func int32(_ value: Int) -> Bytes {
        raw(Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }))
    }
    func string(_ text: String) -> Bytes { raw(Data(text.utf8) + [0]) }
    func raw(_ bytes: Data) -> Bytes { Bytes(data: data + bytes) }

    /// “Byte1(type) Int32 length of message contents in bytes, including self”.
    static func message(_ type: Character, _ body: Bytes = Bytes()) -> Data {
        Bytes().byte(type).int32(body.data.count + 4).raw(body.data).data
    }
}

extension Data {
    /// Reads `51 00 00 00`, ignoring white space.
    init(hex: String) {
        let digits = hex.filter { !$0.isWhitespace }
        self.init(stride(from: 0, to: digits.count, by: 2).map { offset in
            let start = digits.index(digits.startIndex, offsetBy: offset)
            return UInt8(digits[start...].prefix(2), radix: 16) ?? 0
        })
    }

    var hex: String { map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined(separator: " ") }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
