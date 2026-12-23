/// The escapes of the strings and of the quoted names of GoogleSQL, which are the same.
enum GoogleSQLEscapes {
    /// `nil` if there is an escape that the server does not accept.
    static func decoded(_ units: some Collection<UInt16>) -> String? {
        guard units.contains(.backslash) else { return String(decoding: Array(units), as: UTF16.self) }
        var output: [UInt16] = []
        var rest = Array(units)[...]
        while let unit = rest.popFirst() {
            guard unit == .backslash else { output.append(unit); continue }
            guard let kind = rest.popFirst() else { return nil }
            switch kind {
            case .backslash, .question, .doubleQuote, .quote, .backtick: output.append(kind)
            case 0x61 /* a */: output.append(0x07)
            case 0x62 /* b */: output.append(0x08)
            case 0x66 /* f */: output.append(0x0C)
            case 0x6E /* n */: output.append(.lineFeed)
            case 0x72 /* r */: output.append(.carriageReturn)
            case 0x74 /* t */: output.append(.tab)
            case 0x76 /* v */: output.append(0x0B)
            case 0x78, 0x58 /* x, X */: guard append(digits: 2, of: &rest, to: &output) else { return nil }
            case 0x75 /* u */: guard append(digits: 4, of: &rest, to: &output) else { return nil }
            case 0x55 /* U */: guard append(digits: 8, of: &rest, to: &output) else { return nil }
            case .zero...(.zero + 3):
                let digits = rest.prefix(2)
                guard digits.count == 2, digits.allSatisfy({ $0 >= .zero && $0 <= .zero + 7 }) else { return nil }
                rest = rest.dropFirst(2)
                output.append(digits.reduce(kind - .zero) { $0 * 8 + ($1 - .zero) })
            default: return nil
            }
        }
        return String(decoding: output, as: UTF16.self)
    }

    private static func append(digits count: Int, of rest: inout ArraySlice<UInt16>, to output: inout [UInt16]) -> Bool {
        let digits = rest.prefix(count)
        var value: UInt32 = 0
        for digit in digits {
            guard let digit = digit.hexValue else { return false }
            value = value << 4 | UInt32(digit)
        }
        guard digits.count == count, let scalar = Unicode.Scalar(value) else { return false }
        rest = rest.dropFirst(count)
        output += Array(String(Character(scalar)).utf16)
        return true
    }
}
