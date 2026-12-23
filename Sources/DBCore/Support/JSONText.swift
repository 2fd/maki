import Foundation

/// Strict JSON (RFC 8259) without decoding it: numbers keep every digit and there is no depth limit to crash on.
enum JSONText {
    struct Invalid: Error {
        /// Byte offset of the first mistake.
        var offset: Int
    }

    /// Removes white space between tokens. Throws unless `text` is one valid JSON value.
    static func compact(_ text: String) throws(Invalid) -> String {
        var scanner = Scanner(bytes: Array(text.utf8))
        try scanner.scan()
        return String(decoding: scanner.output, as: UTF8.self)
    }

    /// A JSON string literal. C1 controls are escaped too: some terminals obey them.
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingScalars { scalar in
            switch scalar {
            case "\"": "\\\""
            case "\\": "\\\\"
            case "\n": "\\n"
            case "\r": "\\r"
            case "\t": "\\t"
            case "\0"..."\u{1F}", "\u{7F}"..."\u{9F}": "\\u00" + Data([UInt8(scalar.value)]).hexString
            default: nil
            }
        } + "\""
    }

    private struct Scanner {
        private enum Expected { case value, valueOrEnd, key, keyOrEnd, separator }

        let bytes: [UInt8]
        var output: [UInt8] = []
        private var index = 0
        /// Closing brackets still owed.
        private var closers: [UInt8] = []

        init(bytes: [UInt8]) { self.bytes = bytes; output.reserveCapacity(bytes.count) }

        mutating func scan() throws(Invalid) {
            var expected = Expected.value
            while let byte = nextToken() {
                switch (expected, byte) {
                case (.valueOrEnd, UInt8(ascii: "]")), (.keyOrEnd, UInt8(ascii: "}")):
                    closers.removeLast()
                    take()
                    expected = .separator
                case (.value, UInt8(ascii: "{")), (.valueOrEnd, UInt8(ascii: "{")):
                    closers.append(UInt8(ascii: "}"))
                    take()
                    expected = .keyOrEnd
                case (.value, UInt8(ascii: "[")), (.valueOrEnd, UInt8(ascii: "[")):
                    closers.append(UInt8(ascii: "]"))
                    take()
                    expected = .valueOrEnd
                case (.value, _), (.valueOrEnd, _):
                    try takeScalarValue(byte)
                    expected = .separator
                case (.key, UInt8(ascii: "\"")), (.keyOrEnd, UInt8(ascii: "\"")):
                    try takeString()
                    guard nextToken() == UInt8(ascii: ":") else { throw Invalid(offset: index) }
                    take()
                    expected = .value
                case (.separator, UInt8(ascii: ",")) where !closers.isEmpty:
                    take()
                    expected = closers.last == UInt8(ascii: "}") ? .key : .value
                case (.separator, _) where byte == closers.last:
                    closers.removeLast()
                    take()
                default:
                    throw Invalid(offset: index)
                }
            }
            guard expected == .separator, closers.isEmpty else { throw Invalid(offset: index) }
        }

        private mutating func nextToken() -> UInt8? {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
            return index < bytes.count ? bytes[index] : nil
        }

        private mutating func take() { output.append(bytes[index]); index += 1 }

        private mutating func takeScalarValue(_ byte: UInt8) throws(Invalid) {
            if byte == UInt8(ascii: "\"") { return try takeString() }
            let start = index
            while index < bytes.count, Unicode.Scalar(bytes[index]).isASCIIAlphanumeric || "+-.".utf8.contains(bytes[index]) { index += 1 }
            let word = String(decoding: bytes[start..<index], as: UTF8.self)
            guard ["true", "false", "null"].contains(word) || NumberText.isJSONNumber(word) else { throw Invalid(offset: start) }
            output.append(contentsOf: bytes[start..<index])
        }

        private mutating func takeString() throws(Invalid) {
            let start = index
            take()
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""):
                    return take()
                case UInt8(ascii: "\\"):
                    take()
                    guard index < bytes.count, "\"\\/bfnrtu".utf8.contains(bytes[index]) else { throw Invalid(offset: index) }
                    let digits = bytes[index] == UInt8(ascii: "u") ? 4 : 0
                    take()
                    for _ in 0..<digits {
                        guard index < bytes.count, Unicode.Scalar(bytes[index]).hexDigitValue != nil else { throw Invalid(offset: index) }
                        take()
                    }
                case 0..<0x20:
                    throw Invalid(offset: index)
                default:
                    take()
                }
            }
            throw Invalid(offset: start)
        }
    }
}
