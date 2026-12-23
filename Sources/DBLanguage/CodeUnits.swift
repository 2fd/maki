// The scanners work on UTF-16 code units: editor ranges are UTF-16, and comparing units avoids the surprises of
// `Character` and `String` equality (grapheme clusters, canonical equivalence) in security decisions.

extension UInt16 {
    static let nul: UInt16 = 0x00, tab: UInt16 = 0x09, lineFeed: UInt16 = 0x0A, carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20, bang: UInt16 = 0x21, doubleQuote: UInt16 = 0x22, hash: UInt16 = 0x23
    static let dollar: UInt16 = 0x24, ampersand: UInt16 = 0x26, quote: UInt16 = 0x27
    static let openParen: UInt16 = 0x28, closeParen: UInt16 = 0x29, star: UInt16 = 0x2A, plus: UInt16 = 0x2B
    static let comma: UInt16 = 0x2C, minus: UInt16 = 0x2D, dot: UInt16 = 0x2E, slash: UInt16 = 0x2F
    static let zero: UInt16 = 0x30, nine: UInt16 = 0x39, colon: UInt16 = 0x3A, semicolon: UInt16 = 0x3B
    static let less: UInt16 = 0x3C, equal: UInt16 = 0x3D, greater: UInt16 = 0x3E, question: UInt16 = 0x3F
    static let at: UInt16 = 0x40, openBracket: UInt16 = 0x5B, backslash: UInt16 = 0x5C, closeBracket: UInt16 = 0x5D
    static let underscore: UInt16 = 0x5F, backtick: UInt16 = 0x60, percent: UInt16 = 0x25, caret: UInt16 = 0x5E, tilde: UInt16 = 0x7E
    static let byteOrderMark: UInt16 = 0xFEFF
    static let openBrace: UInt16 = 0x7B, pipe: UInt16 = 0x7C, closeBrace: UInt16 = 0x7D, delete: UInt16 = 0x7F

    /// ASCII lowercase of a letter; other units unchanged.
    var lowercasedASCII: UInt16 { self >= 0x41 && self <= 0x5A ? self | 0x20 : self }
    var uppercasedASCII: UInt16 { self >= 0x61 && self <= 0x7A ? self & ~0x20 : self }
    var isASCIILetter: Bool { let lower = self | 0x20; return lower >= 0x61 && lower <= 0x7A && self < 0x80 }
    var isDigit: Bool { self >= .zero && self <= .nine }
    var isHexDigit: Bool { hexValue != nil }
    /// `\t \n \v \f \r` and space.
    var isSpace: Bool { self == .space || (self >= .tab && self <= .carriageReturn) }
    var isNewline: Bool { self == .lineFeed || self == .carriageReturn }
    var isControl: Bool { self < 0x20 || self == .delete }
    /// Letters, digits, `_`, `$` and everything outside ASCII: what PostgreSQL, MySQL and SQLite accept inside a word.
    var isWordPart: Bool { isASCIILetter || isDigit || self == .underscore || self == .dollar || self >= 0x80 }

    /// Value of a hexadecimal digit.
    var hexValue: Int? {
        if isDigit { return Int(self - .zero) }
        let lower = self | 0x20
        return self < 0x80 && lower >= 0x61 && lower <= 0x66 ? Int(lower - 0x61) + 10 : nil
    }
}

extension Array where Element == UInt16 {
    /// The unit at `index`, or nil outside the text.
    func unit(at index: Int) -> UInt16? { index >= 0 && index < count ? self[index] : nil }

    func text(in range: Range<Int>) -> String { String(decoding: self[range.clamped(to: 0..<count)], as: UTF16.self) }

    /// The text with ASCII letters in uppercase. Unlike `uppercased()`, `ſ` does not turn into `S`.
    func keyword(in range: Range<Int>) -> String {
        guard self[range].allSatisfy({ $0 < 0x80 }) else { return String(decoding: self[range].map(\.uppercasedASCII), as: UTF16.self) }
        return String(unsafeUninitializedCapacity: range.count) { copyBytes(in: range, to: $0.baseAddress) { UInt8(truncatingIfNeeded: $0.uppercasedASCII) } }
    }

    /// The text of units that are bytes of UTF-8.
    func utf8Text(in range: Range<Int>) -> String {
        String(unsafeUninitializedCapacity: range.count) { copyBytes(in: range, to: $0.baseAddress) { UInt8(truncatingIfNeeded: $0) } }
    }

    /// - Returns: How many.
    func copyBytes(in range: Range<Int>, to target: UnsafeMutablePointer<UInt8>?, _ byte: (UInt16) -> UInt8) -> Int {
        guard let target else { return 0 }
        withUnsafeBufferPointer { units in
            for index in range { target[index - range.lowerBound] = byte(units[index]) }
        }
        return range.count
    }

    func hasPrefix(_ prefix: [UInt16], at index: Int) -> Bool {
        guard index >= 0, index <= count, count - index >= prefix.count else { return false }
        for offset in prefix.indices where self[index + offset] != prefix[offset] { return false }
        return true
    }

    /// First index at or after `start` whose unit does not satisfy `condition`.
    func end(from start: Int, while condition: (UInt16) -> Bool) -> Int {
        var index = start
        while index < count, condition(self[index]) { index += 1 }
        return index
    }
}
