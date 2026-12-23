import Foundation

/// Reads the few structures of keys and certificates that macOS does not. It only takes DER as it must be written: whatever else is `nil`.
struct DERReader {
    enum Tag {
        static let integer: UInt8 = 0x02, bitString: UInt8 = 0x03, octetString: UInt8 = 0x04, null: UInt8 = 0x05
        static let objectIdentifier: UInt8 = 0x06, sequence: UInt8 = 0x30
        static func context(_ number: UInt8) -> UInt8 { 0xA0 | number }
    }

    private var rest: ArraySlice<UInt8>

    init(_ bytes: some Sequence<UInt8>) { rest = ArraySlice(Array(bytes)) }
    private init(slice: ArraySlice<UInt8>) { rest = slice }

    var isAtEnd: Bool { rest.isEmpty }
    var nextTag: UInt8? { rest.first }

    /// The content of the next element, which must have this tag. Nothing is taken otherwise.
    mutating func take(_ tag: UInt8) -> ArraySlice<UInt8>? {
        guard rest.first == tag, rest.count >= 2 else { return nil }
        var position = rest.startIndex + 1
        var length = Int(rest[position])
        position += 1
        if length >= 0x80 {
            let count = length & 0x7F
            // No key needs more than 4 bytes for its length, and without a length (0x80) it is not DER.
            guard (1...4).contains(count), rest.endIndex - position >= count else { return nil }
            length = rest[position..<(position + count)].reduce(0) { $0 << 8 | Int($1) }
            position += count
        }
        guard rest.endIndex - position >= length else { return nil }
        defer { rest = rest[(position + length)...] }
        return rest[position..<(position + length)]
    }

    mutating func sequence() -> DERReader? { take(Tag.sequence).map(DERReader.init(slice:)) }
    mutating func element(_ tag: UInt8) -> DERReader? { take(tag).map(DERReader.init(slice:)) }
    mutating func octets() -> Data? { take(Tag.octetString).map { Data($0) } }

    /// `nil` too for one that is negative or does not fit.
    mutating func integer() -> Int? {
        guard let bytes = take(Tag.integer), let first = bytes.first, first < 0x80, bytes.count <= 8 else { return nil }
        return bytes.reduce(0) { $0 << 8 | Int($1) }
    }

    /// With dots, as people write it.
    mutating func objectIdentifier() -> String? {
        guard let bytes = take(Tag.objectIdentifier), let last = bytes.last, last < 0x80, bytes.count <= 32 else { return nil }
        var numbers: [UInt64] = [], current: UInt64 = 0
        for byte in bytes {
            guard current < 1 << 56 else { return nil }
            current = current << 7 | UInt64(byte & 0x7F)
            if byte < 0x80 { numbers.append(current); current = 0 }
        }
        let first = min(numbers[0] / 40, 2)
        return ([first, numbers[0] - first * 40] + numbers.dropFirst()).map(String.init).joined(separator: ".")
    }
}

/// Blocks between `-----BEGIN …-----` and `-----END …-----`.
struct PEMBlock {
    let label: String
    /// `Proc-Type` and `DEK-Info`, in keys that old versions of OpenSSL encrypted.
    let headers: [String: String]
    let content: Data

    /// Skips the ones that are broken.
    static func all(in data: Data) -> [PEMBlock] {
        String(decoding: data, as: UTF8.self).components(separatedBy: "-----BEGIN ").dropFirst().compactMap { text in
            guard let labelEnd = text.range(of: "-----"),
                  let end = text.range(of: "-----END \(text[..<labelEnd.lowerBound])-----", range: labelEnd.upperBound..<text.endIndex) else { return nil }
            var headers: [String: String] = [:], body = ""
            for line in text[labelEnd.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
                if let colon = line.firstIndex(of: ":") {
                    headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                } else {
                    body += line
                }
            }
            guard let content = Data(base64Encoded: body, options: .ignoreUnknownCharacters), !content.isEmpty else { return nil }
            return PEMBlock(label: String(text[..<labelEnd.lowerBound]), headers: headers, content: content)
        }
    }
}
