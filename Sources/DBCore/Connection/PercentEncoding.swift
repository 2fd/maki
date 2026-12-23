import Foundation

enum PercentEncoding {
    struct Decoded {
        var text: String
        /// The text mixes valid escapes with a loose `%`: whoever wrote it did not encode it, so it is kept as is.
        var isAmbiguous = false
        var hasEscapes = false
    }

    /// Tolerant: a `%` that does not start an escape stands for itself (CON-3).
    static func decode(_ scalars: Scalars) -> Decoded {
        let literal = String(scalars)
        guard scalars.contains("%") else { return Decoded(text: literal) }
        var bytes: [UInt8] = []
        var escapes = 0, loose = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if scalars[index] == "%" {
                if index + 2 < scalars.endIndex, let high = scalars[index + 1].hexDigitValue, let low = scalars[index + 2].hexDigitValue {
                    bytes.append(high << 4 | low)
                    escapes += 1
                    index += 3
                    continue
                }
                loose += 1
            }
            bytes.append(contentsOf: String(scalars[index]).utf8)
            index += 1
        }
        guard escapes > 0 else { return Decoded(text: literal) }
        guard loose == 0, let text = String(validating: bytes, as: UTF8.self) else { return Decoded(text: literal, isAmbiguous: true) }
        return Decoded(text: text, hasEscapes: true)
    }

    /// Encodes everything but RFC 3986 unreserved characters and `extra`.
    static func encode(_ text: String, allowing extra: String = "") -> String {
        let extra = Set(extra.utf8)
        var output: [UInt8] = []
        for byte in text.utf8 {
            let scalar = Unicode.Scalar(byte)
            if scalar.isASCIIAlphanumeric || "-._~".utf8.contains(byte) || extra.contains(byte) {
                output.append(byte)
            } else {
                output.append(UInt8(ascii: "%"))
                output.append(contentsOf: Data([byte]).hexString.uppercased().utf8)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
