import Foundation

/// Text that comes from servers, files or arguments, made safe to print. A terminal obeys control characters, and directional
/// ones change the order of the words around them.
enum TerminalText {
    /// One line. What is not safe becomes `\n`, `\t` or `\u{1b}`.
    static func escaped(_ text: String) -> String {
        replacingUnsafe(in: text) { scalar in
            switch scalar {
            case "\n": "\\n"
            case "\r": "\\r"
            case "\t": "\\t"
            default: "\\u{\(String(scalar.value, radix: 16))}"
            }
        }
    }

    /// The same document for whoever reads it as JSON: outside of its strings only line breaks can be there, and they stay.
    static func escapedJSON(_ json: String) -> String {
        replacingUnsafe(in: json) { scalar in
            scalar.value < 0x20 ? nil : scalar.utf16.map { String(format: "\\u%04x", $0) }.joined()
        }
    }

    private static func replacingUnsafe(in text: String, with replacement: (Unicode.Scalar) -> String?) -> String {
        guard text.unicodeScalars.contains(where: isUnsafe) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isUnsafe(scalar), let safe = replacement(scalar) { result.append(contentsOf: safe.unicodeScalars) } else { result.append(scalar) }
        }
        return String(result)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value < 0x20 || scalar.value >= 0x7F else { return false }
        return switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: scalar.properties.isBidiControl
        }
    }
}
