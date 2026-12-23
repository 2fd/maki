import Foundation

/// JSON as a text that belongs to the user: nothing here reads its values, so none of them changes.
enum JSONText {
    private static let maximumIndent = 32

    /// Objects and arrays only: a number alone is also JSON, but nobody thinks of it that way.
    static func isJSON(_ text: String) -> Bool {
        guard let first = text.utf8.first(where: { !isSpace($0) }), first == 0x7B || first == 0x5B else { return false }
        return text.utf8.count <= KeyTabModel.maximumEditable && (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }

    static func compact(_ text: String) -> String { rewritten(text, isPretty: false) }
    /// One field or element in each line.
    static func pretty(_ text: String) -> String { rewritten(text, isPretty: true) }

    private static func rewritten(_ text: String, isPretty: Bool) -> String {
        let bytes = Array(text.utf8)
        var output: [UInt8] = [], depth = 0, isInString = false, isEscaped = false
        output.reserveCapacity(bytes.count)
        func breakLine() {
            output.append(0x0A)
            // Without a limit, a text full of brackets would grow with the square of its size.
            output.append(contentsOf: repeatElement(0x20, count: 2 * min(depth, maximumIndent)))
        }
        for (index, byte) in bytes.enumerated() {
            if isInString {
                output.append(byte)
                if isEscaped { isEscaped = false } else if byte == 0x5C { isEscaped = true } else if byte == 0x22 { isInString = false }
                continue
            }
            if isSpace(byte) { continue }
            guard isPretty else {
                output.append(byte)
                isInString = byte == 0x22
                continue
            }
            switch byte {
            case 0x7B, 0x5B:
                output.append(byte)
                depth += 1
                if let next = bytes[(index + 1)...].first(where: { !isSpace($0) }), next != 0x7D, next != 0x5D { breakLine() }
            case 0x7D, 0x5D:
                depth = max(depth - 1, 0)
                if let last = output.last, last != 0x7B, last != 0x5B { breakLine() }
                output.append(byte)
            case 0x2C:
                output.append(byte)
                breakLine()
            case 0x3A: output.append(contentsOf: [byte, 0x20])
            default:
                output.append(byte)
                isInString = byte == 0x22
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func isSpace(_ byte: UInt8) -> Bool { [0x20, 0x09, 0x0A, 0x0D].contains(byte) }
}
