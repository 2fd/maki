import Foundation

/// SASLprep (RFC 4013) with the fallback of PostgreSQL: a password that the profile forbids is used as typed.
///
/// ASCII passes unchanged. The bidirectional rule of RFC 3454 is not checked; it would only matter for a right-to-left password
/// that breaks the rule and also changes under normalization.
enum SASLprep {
    static func prepare(_ text: String) -> String {
        guard !text.utf8.allSatisfy({ $0 < 0x80 }) else { return text }
        var mapped = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isNonASCIISpace(scalar) { mapped.append(" ") } else if !isMappedToNothing(scalar) { mapped.append(scalar) }
        }
        let prepared = String(mapped).precomposedStringWithCompatibilityMapping
        let isAllowed = !prepared.isEmpty && prepared.unicodeScalars.allSatisfy { !isProhibited($0) }
        return isAllowed ? prepared : text
    }

    /// RFC 3454, table B.1, without U+200B, which PostgreSQL treats as a space.
    private static func isMappedToNothing(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x034F, 0x1806, 0x180B...0x180D, 0x200C...0x200D, 0x2060, 0xFE00...0xFE0F, 0xFEFF: true
        default: false
        }
    }

    /// RFC 3454, table C.1.2.
    private static func isNonASCIISpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00A0, 0x1680, 0x2000...0x200B, 0x202F, 0x205F, 0x3000: true
        default: false
        }
    }

    /// RFC 3454, tables A.1 (unassigned in Unicode 3.2) and C.2.1 to C.9.
    private static func isProhibited(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0...0x1F, 0x7F...0x9F, 0x0340, 0x0341, 0x06DD, 0x070F, 0x180E, 0x200C...0x200F, 0x2028...0x202E, 0x2060...0x2063,
             0x206A...0x206F, 0x2FF0...0x2FFB, 0xE000...0xF8FF, 0xFDD0...0xFDEF, 0xFEFF, 0xFFF9...0xFFFD, 0x1D173...0x1D17A,
             0xE0000...0x10FFFF:
            return true
        default:
            guard let age = scalar.properties.age, scalar.value & 0xFFFE != 0xFFFE else { return true }
            return age.major > 3 || (age.major == 3 && age.minor > 2)
        }
    }
}
