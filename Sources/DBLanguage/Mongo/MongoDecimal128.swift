import Foundation

/// IEEE 754 decimal128 in the binary integer encoding that BSON uses. Keeps the exact bits; text conversion is exact
/// both ways and follows the BSON decimal128 specification.
public struct MongoDecimal128: Sendable, Hashable, CustomStringConvertible, LosslessStringConvertible {
    private let high: UInt64
    private let low: UInt64

    private static let bias = 6176
    private static let maximumExponent = 6111
    private static let minimumExponent = -6176
    private static let maximumDigits = 34
    private static let maximumCoefficient: UInt128 = 9_999_999_999_999_999_999_999_999_999_999_999

    private init(high: UInt64, low: UInt64) { self.high = high; self.low = low }

    /// 16 bytes, least significant first, as they appear in BSON.
    public init?(bytes: Data) {
        guard bytes.count == 16 else { return nil }
        let word = { (part: Data) in part.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        self.init(high: word(bytes.suffix(8)), low: word(bytes.prefix(8)))
    }

    public var bytes: Data {
        [low, high].reduce(into: Data(capacity: 16)) { data, word in
            withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
        }
    }

    // MARK: Text

    /// Reads `1.50`, `-2E+10`, `NaN` or `Infinity`. `nil` for bad syntax and for numbers that do not fit exactly.
    public init?(_ description: String) {
        var text = description.utf8[...]
        let isNegative = text.first == 0x2D
        if isNegative || text.first == 0x2B { text = text.dropFirst() }
        let signBit: UInt64 = isNegative ? 1 << 63 : 0

        switch String(decoding: text, as: UTF8.self).lowercased() {
        case "inf", "infinity":
            self.init(high: signBit | 0x7800_0000_0000_0000, low: 0)
            return
        case "nan":
            self.init(high: 0x7C00_0000_0000_0000, low: 0)
            return
        default: break
        }

        guard var (digits, exponent) = Self.number(in: text) else { return nil }
        // Trailing zeros move to the exponent when there are too many digits or the exponent is too small.
        while digits.count > 1, digits.last == 0, digits.count > Self.maximumDigits || exponent < Self.minimumExponent {
            digits.removeLast()
            exponent += 1
        }
        if digits == [0] {
            exponent = min(max(exponent, Self.minimumExponent), Self.maximumExponent)
        }
        while exponent > Self.maximumExponent, digits.count < Self.maximumDigits {
            digits.append(0)
            exponent -= 1
        }
        guard digits.count <= Self.maximumDigits, (Self.minimumExponent...Self.maximumExponent).contains(exponent) else { return nil }

        let coefficient = digits.reduce(UInt128(0)) { $0 * 10 + UInt128($1) }
        self.init(high: signBit | UInt64(exponent + Self.bias) << 49 | UInt64(truncatingIfNeeded: coefficient >> 64),
                  low: UInt64(truncatingIfNeeded: coefficient))
    }

    /// Digits without leading zeros (at least one) and the exponent of the last one.
    private static func number(in text: Substring.UTF8View) -> (digits: [UInt8], exponent: Int)? {
        var digits: [UInt8] = []
        var hasDigits = false
        var fraction = 0
        var hasPoint = false
        var index = text.startIndex
        while index < text.endIndex {
            let byte = text[index]
            if (0x30...0x39).contains(byte) {
                hasDigits = true
                if hasPoint { fraction += 1 }
                if !digits.isEmpty || byte != 0x30 { digits.append(byte - 0x30) }
            } else if byte == 0x2E, !hasPoint {
                hasPoint = true
            } else {
                break
            }
            index = text.index(after: index)
        }
        guard hasDigits else { return nil }
        var exponent = 0
        if index < text.endIndex {
            guard text[index] | 0x20 == 0x65 else { return nil }
            let rest = text[text.index(after: index)...]
            let unsigned = rest.first == 0x2B || rest.first == 0x2D ? rest.dropFirst() : rest
            guard !unsigned.isEmpty, unsigned.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            // Anything this large is out of range already; the cap only prevents overflow.
            let magnitude = Int(String(decoding: unsigned, as: UTF8.self)).map { min($0, 1 << 40) } ?? 1 << 40
            exponent = rest.first == 0x2D ? -magnitude : magnitude
        }
        return (digits.isEmpty ? [0] : digits, exponent - fraction)
    }

    public var description: String {
        let sign = high >> 63 == 1 ? "-" : ""
        let combination = high >> 58 & 0x1F
        if combination == 0x1F { return "NaN" }
        if combination == 0x1E { return sign + "Infinity" }

        let isLargeCoefficient = combination >> 3 == 3
        let biased = isLargeCoefficient ? high >> 47 & 0x3FFF : high >> 49 & 0x3FFF
        var coefficient = UInt128(high & 0x1_FFFF_FFFF_FFFF) << 64 | UInt128(low)
        // Encodings beyond 34 digits are not canonical and stand for zero.
        if isLargeCoefficient || coefficient > Self.maximumCoefficient { coefficient = 0 }

        let digits = String(coefficient)
        let exponent = Int(biased) - Self.bias
        let adjusted = exponent + digits.count - 1
        if exponent <= 0, adjusted >= -6 {
            if exponent == 0 { return sign + digits }
            let point = digits.count + exponent
            if point > 0 { return "\(sign)\(digits.prefix(point)).\(digits.dropFirst(point))" }
            return sign + "0." + String(repeating: "0", count: -point) + digits
        }
        let fraction = digits.count > 1 ? "." + digits.dropFirst() : ""
        return "\(sign)\(digits.prefix(1))\(fraction)E\(adjusted < 0 ? "-" : "+")\(abs(adjusted))"
    }
}
