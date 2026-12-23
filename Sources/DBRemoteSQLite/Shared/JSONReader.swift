import Foundation

/// Reads JSON in one pass, value by value, without making a tree of it: an answer can have millions of values, and a BLOB of D1 is a list of
/// numbers. Numbers are given as they are written, because their digits matter.
///
/// What it does not expect is an error or is skipped, and nothing here calls itself, so no answer can take the stack.
struct JSONReader {
    /// The text is not JSON, or it is cut.
    struct Malformed: Error {}
    enum Kind { case null, flag, number, string, array, object }

    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    // MARK: Looking

    mutating func kind() throws -> Kind {
        switch try peek() {
        case UInt8(ascii: "{"): return .object
        case UInt8(ascii: "["): return .array
        case UInt8(ascii: "\""): return .string
        case UInt8(ascii: "t"), UInt8(ascii: "f"): return .flag
        case UInt8(ascii: "n"): return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return .number
        default: throw Malformed()
        }
    }

    private mutating func peek() throws -> UInt8 {
        while index < bytes.count, bytes[index] == 0x20 || (0x09...0x0D).contains(bytes[index]) { index += 1 }
        guard index < bytes.count else { throw Malformed() }
        return bytes[index]
    }

    private mutating func take(_ byte: UInt8) throws {
        guard try peek() == byte else { throw Malformed() }
        index += 1
    }

    /// Nothing may follow the value.
    mutating func end() throws { if (try? peek()) != nil { throw Malformed() } }

    // MARK: Groups

    /// `body` has to take the value of each key.
    mutating func object(_ body: (inout JSONReader, String) throws -> Void) throws {
        try take(UInt8(ascii: "{"))
        if try peek() == UInt8(ascii: "}") { return index += 1 }
        while true {
            let key = try string()
            try take(UInt8(ascii: ":"))
            try body(&self, key)
            if try peek() == UInt8(ascii: "}") { return index += 1 }
            try take(UInt8(ascii: ","))
        }
    }

    /// `body` has to take each value.
    mutating func array(_ body: (inout JSONReader) throws -> Void) throws {
        try take(UInt8(ascii: "["))
        if try peek() == UInt8(ascii: "]") { return index += 1 }
        while true {
            try body(&self)
            if try peek() == UInt8(ascii: "]") { return index += 1 }
            try take(UInt8(ascii: ","))
        }
    }

    // MARK: One value of a kind

    mutating func string() throws -> String {
        try take(UInt8(ascii: "\""))
        let start = index
        while index < bytes.count, bytes[index] != UInt8(ascii: "\""), bytes[index] != UInt8(ascii: "\\") { index += 1 }
        guard index < bytes.count else { throw Malformed() }
        if bytes[index] == UInt8(ascii: "\"") {
            defer { index += 1 }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
        var text = Array(bytes[start..<index])
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""): return String(decoding: text, as: UTF8.self)
            case UInt8(ascii: "\\"): try takeEscape(&text)
            default: text.append(byte)
            }
        }
        throw Malformed()
    }

    private mutating func takeEscape(_ text: inout [UInt8]) throws {
        guard index < bytes.count else { throw Malformed() }
        let byte = bytes[index]
        index += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): text.append(byte)
        case UInt8(ascii: "b"): text.append(0x08)
        case UInt8(ascii: "f"): text.append(0x0C)
        case UInt8(ascii: "n"): text.append(0x0A)
        case UInt8(ascii: "r"): text.append(0x0D)
        case UInt8(ascii: "t"): text.append(0x09)
        case UInt8(ascii: "u"):
            var unit = try takeUnit()
            if UTF16.isLeadSurrogate(unit), index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                let start = index
                index += 2
                let trail = try takeUnit()
                if UTF16.isTrailSurrogate(trail) {
                    let scalar = UTF16.decode(UTF16.EncodedScalar([unit, trail]))
                    return text.append(contentsOf: String(Character(scalar)).utf8)
                }
                index = start
            }
            // Half of a pair is no character.
            if UTF16.isSurrogate(unit) { unit = 0xFFFD }
            text.append(contentsOf: String(decoding: [unit], as: UTF16.self).utf8)
        default: throw Malformed()
        }
    }

    private mutating func takeUnit() throws -> UInt16 {
        guard index + 4 <= bytes.count, bytes[index..<(index + 4)].allSatisfy({ $0 < 0x80 && Character(Unicode.Scalar($0)).isHexDigit }),
              let unit = UInt16(String(decoding: bytes[index..<(index + 4)], as: UTF8.self), radix: 16) else { throw Malformed() }
        index += 4
        return unit
    }

    private static func isPartOfNumber(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"): true
        default: false
        }
    }

    mutating func number() throws -> String {
        guard try kind() == .number else { throw Malformed() }
        let start = index
        while index < bytes.count, Self.isPartOfNumber(bytes[index]) { index += 1 }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard Double(text) != nil else { throw Malformed() }
        return text
    }

    mutating func flag() throws -> Bool {
        let isTrue = try peek() == UInt8(ascii: "t")
        try take(word: isTrue ? "true" : "false")
        return isTrue
    }

    private mutating func take(word: StaticString) throws {
        let count = word.utf8CodeUnitCount
        guard index + count <= bytes.count, bytes[index..<(index + count)].elementsEqual(UnsafeBufferPointer(start: word.utf8Start, count: count)) else { throw Malformed() }
        index += count
    }

    /// `[31, 139]`, which is how D1 writes a BLOB.
    mutating func byteList() throws -> Data {
        var data = Data()
        try array { reader in
            guard let byte = UInt8(try reader.number()) else { throw Malformed() }
            data.append(byte)
        }
        return data
    }

    mutating func skip() throws {
        var closers: [UInt8] = []
        repeat {
            switch try peek() {
            case UInt8(ascii: "{"): closers.append(UInt8(ascii: "}")); index += 1
            case UInt8(ascii: "["): closers.append(UInt8(ascii: "]")); index += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard closers.popLast() == bytes[index] else { throw Malformed() }
                index += 1
            case UInt8(ascii: ","), UInt8(ascii: ":"):
                guard !closers.isEmpty else { throw Malformed() }
                index += 1
            case UInt8(ascii: "\""): try skipString()
            case UInt8(ascii: "n"): try take(word: "null")
            case UInt8(ascii: "t"), UInt8(ascii: "f"): _ = try flag()
            default: _ = try number()
            }
        } while !closers.isEmpty
    }

    private mutating func skipString() throws {
        index += 1
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
        guard index < bytes.count else { throw Malformed() }
        index += 1
    }

    // MARK: Values that a service can leave out, or write in more than one way

    /// `nil`, and the value is skipped, if it is not a string.
    mutating func optionalString() throws -> String? {
        if try kind() == .string { return try string() }
        try skip()
        return nil
    }

    /// A number, or a string with one. A fraction is cut.
    mutating func optionalInteger() throws -> Int64? {
        switch try kind() {
        case .number:
            let text = try number()
            return Int64(text) ?? Double(text).flatMap { Int64(exactly: $0.rounded(.towardZero)) }
        case .string: return Int64(try string())
        default:
            try skip()
            return nil
        }
    }

    mutating func optionalFlag() throws -> Bool? {
        if try kind() == .flag { return try flag() }
        try skip()
        return nil
    }
}
