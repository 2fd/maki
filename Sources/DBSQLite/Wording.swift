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

func counted(_ count: Int, _ noun: String) -> String {
    "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(noun)\(count == 1 ? "" : "s")"
}

func byteCount(_ bytes: Int64) -> String { max(0, bytes).formatted(.byteCount(style: .file, spellsOutZero: false).locale(Locale(identifier: "en_US"))) }

extension String {
    /// Text of a database in one short line, and without characters that change how the rest is shown.
    var printable: String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(500).map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: "\u{FFFD}"
            default: scalar
            }
        }))
    }

    /// Two names of SQLite are the same if only the capitals of ASCII change.
    var folded: String { String(decoding: utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }, as: UTF8.self) }

    /// As the name of a table or a column in a statement.
    var asIdentifier: String { SQLDialect.sqlite.quotedIdentifier(self) }
    /// As a string in a statement.
    var asLiteral: String { SQLiteLiteral.text(self) }
}

/// What goes in the report. A file can cause a problem in each of its thousands of objects, and nobody would read them all.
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
    /// The same error with one more sentence for people, for the ones that a database file can cause.
    func adding(_ text: String) -> DBError {
        func joined(_ message: String) -> String { message + (message.hasSuffix(".") ? " " : ". ") + text }
        switch self {
        case .server(var error):
            error.message = joined(error.message)
            return .server(error)
        case .unsupported(let message): return .unsupported(joined(message))
        case .conflict(let message): return .conflict(joined(message))
        case .file(let message): return .file(joined(message))
        case .timeout(let message): return .timeout(joined(message))
        case .connection(let message): return .connection(joined(message))
        case .syntax(let message, let position): return .syntax(message: joined(message), position: position)
        case .authentication, .tls, .tunnel, .outcomeUnknown, .protocolViolation, .cancelled: return self
        }
    }
}
