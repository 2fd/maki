import Foundation

/// Scanners work on Unicode scalars, never on `Character`: a quote followed by a combining mark is a single
/// `Character` that does not compare equal to the quote, which would let text escape its quoting.
typealias Scalars = ArraySlice<Unicode.Scalar>

extension String {
    var scalars: Scalars { Array(unicodeScalars)[...] }

    init(_ scalars: Scalars) { self = String(String.UnicodeScalarView(scalars)) }

    /// Replaces each scalar for which `replacement` returns text.
    func replacingScalars(_ replacement: (Unicode.Scalar) -> String?) -> String {
        var result = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if let text = replacement(scalar) { result.append(contentsOf: text.unicodeScalars) } else { result.append(scalar) }
        }
        return String(result)
    }

    func containsScalar(_ scalar: Unicode.Scalar) -> Bool { unicodeScalars.contains(scalar) }

    /// Short version of user text for error messages.
    var excerpt: String { count > 40 ? "\(prefix(40))…" : self }
}

extension Unicode.Scalar {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
    var isASCIILetter: Bool { ("a"..."z").contains(self) || ("A"..."Z").contains(self) }
    var isASCIIAlphanumeric: Bool { isASCIIDigit || isASCIILetter }

    /// White space plus the invisible characters that come along when copying from chats and web pages.
    var isBlank: Bool {
        switch self {
        case "\u{200B}"..."\u{200F}", "\u{2060}", "\u{FEFF}": true
        default: properties.isWhitespace
        }
    }

    var hexDigitValue: UInt8? {
        switch self {
        case "0"..."9": UInt8(value - 48)
        case "a"..."f": UInt8(value - 87)
        case "A"..."F": UInt8(value - 55)
        default: nil
        }
    }
}

extension Scalars {
    func trimmingBlanks() -> Scalars {
        guard let start = firstIndex(where: { !$0.isBlank }), let end = lastIndex(where: { !$0.isBlank }) else { return [] }
        return self[start...end]
    }
}

extension Data {
    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(count * 2)
        for byte in self { output.append(digits[Int(byte >> 4)]); output.append(digits[Int(byte & 15)]) }
        return String(decoding: output, as: UTF8.self)
    }

    /// `nil` unless `digits` is an even number of hexadecimal digits.
    init?(hexDigits digits: Scalars) {
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = digits.startIndex
        while index < digits.endIndex {
            guard let high = digits[index].hexDigitValue, let low = digits[index + 1].hexDigitValue else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        self = Data(bytes)
    }
}

enum NumberText {
    /// Decimal number as SQL accepts it: `-12`, `+1.50`, `.5`, `1e-7`.
    static func isSQLNumber(_ text: String) -> Bool { matches(text, strictJSON: false) }
    static func isJSONNumber(_ text: String) -> Bool { matches(text, strictJSON: true) }

    private static func matches(_ text: String, strictJSON: Bool) -> Bool {
        let bytes = Array(text.utf8)
        var index = 0
        func skipDigits() -> Int {
            let start = index
            while index < bytes.count, (48...57).contains(bytes[index]) { index += 1 }
            return index - start
        }
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") || (!strictJSON && bytes[index] == UInt8(ascii: "+")) { index += 1 }
        let first = index
        let whole = skipDigits()
        if strictJSON, whole == 0 || (whole > 1 && bytes[first] == UInt8(ascii: "0")) { return false }
        var fraction = 0
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            fraction = skipDigits()
            if strictJSON, fraction == 0 { return false }
        }
        guard whole + fraction > 0 else { return false }
        if index < bytes.count, bytes[index] | 32 == UInt8(ascii: "e") {
            index += 1
            if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard skipDigits() > 0 else { return false }
        }
        return index == bytes.count
    }
}
