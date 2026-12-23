import DBCore
import Foundation

/// Names for a sentence: `“a”, “b” and “c”`, or the first ones and how many more there are.
func quotedList(_ names: [String]) -> String {
    let limit = 5
    var items = names.prefix(names.count > limit + 1 ? limit : names.count).map { "“\($0.printable)”" }
    if names.count > items.count { items.append("\(names.count - items.count) more") }
    guard let last = items.popLast() else { return "" }
    return items.isEmpty ? last : "\(items.joined(separator: ", ")) and \(last)"
}

extension String {
    /// Text of the server in one short line, and without characters that change how the rest is shown.
    var printable: String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(500).map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: "\u{FFFD}"
            default: scalar
            }
        }))
    }

    /// Only ASCII letters, digits and underscores: a name that is safe in a statement as it is.
    var isWord: Bool {
        !isEmpty && utf8.allSatisfy { $0 == UInt8(ascii: "_") || (0x30...0x39).contains($0) || (0x41...0x5A).contains($0 & ~0x20) }
    }
}

func counted(_ count: Int, _ noun: String) -> String {
    "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(noun)\(count == 1 ? "" : "s")"
}

/// What goes in the report. A file can cause a problem in each of its thousands of statements, and nobody would read them all.
struct WarningList: Sendable {
    private static let limit = 100
    private var texts: [String] = []
    private var hidden = 0

    mutating func append(_ text: String) {
        if texts.count < Self.limit { texts.append(text) } else { hidden += 1 }
    }

    var all: [String] { hidden == 0 ? texts : texts + ["There are \(hidden) more problems like these."] }
}

extension DBError {
    /// The same error with one more sentence for people.
    func adding(_ text: String) -> DBError {
        func joined(_ message: String) -> String { message + (message.hasSuffix(".") ? " " : ". ") + text }
        switch self {
        case .connection(let message): return .connection(joined(message))
        case .authentication(let message): return .authentication(joined(message))
        case .tls(let message): return .tls(joined(message))
        case .tunnel(let message): return .tunnel(joined(message))
        case .syntax(let message, let position): return .syntax(message: joined(message), position: position)
        case .timeout(let message): return .timeout(joined(message))
        case .outcomeUnknown(let message): return .outcomeUnknown(joined(message))
        case .unsupported(let message): return .unsupported(joined(message))
        case .conflict(let message): return .conflict(joined(message))
        case .protocolViolation(let message): return .protocolViolation(joined(message))
        case .file(let message): return .file(joined(message))
        case .cancelled: return .cancelled
        case .server(var error):
            error.message = joined(error.message)
            return .server(error)
        }
    }
}
