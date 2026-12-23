/// The character sets of MySQL that have characters whose second byte is a backslash or a backtick. The server takes the two bytes
/// together, so that byte escapes nothing and closes no name.
enum WideCharacterSet: String, Sendable, Hashable {
    case big5, cp932, gb18030, gbk, sjis

    /// How many bytes the character that starts at `index` has. The ones of four bytes of GB18030 count as four of one, because none of
    /// those bytes means anything else.
    func length(at index: Int, in units: [UInt16]) -> Int {
        guard isFirst(units[index]), let second = units.unit(at: index + 1), isSecond(second) else { return 1 }
        return 2
    }

    private func isFirst(_ byte: UInt16) -> Bool {
        switch self {
        case .big5: (0xA1...0xF9).contains(byte)
        case .cp932, .sjis: (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
        case .gb18030, .gbk: (0x81...0xFE).contains(byte)
        }
    }

    private func isSecond(_ byte: UInt16) -> Bool {
        if (0x40...0x7E).contains(byte) { return true }
        return switch self {
        case .big5: (0xA1...0xFE).contains(byte)
        case .cp932, .sjis: (0x80...0xFC).contains(byte)
        case .gb18030, .gbk: (0x80...0xFE).contains(byte)
        }
    }
}
