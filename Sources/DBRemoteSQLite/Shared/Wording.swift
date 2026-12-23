import DBCore
import Foundation

func counted(_ count: Int, _ noun: String) -> String {
    "\(count.formatted(.number.locale(Locale(identifier: "en_US")))) \(noun)\(count == 1 ? "" : "s")"
}

func byteCount(_ bytes: Int) -> String { max(0, bytes).formatted(.byteCount(style: .decimal, spellsOutZero: false).locale(Locale(identifier: "en_US"))) }

/// `“a”, “b” and “c”`, or the first ones and how many more there are.
func quotedList(_ names: [String]) -> String {
    let limit = 5
    var items = names.prefix(names.count > limit + 1 ? limit : names.count).map { "“\($0.printable())”" }
    if names.count > items.count { items.append("\(names.count - items.count) more") }
    guard let last = items.popLast() else { return "" }
    return items.isEmpty ? last : "\(items.joined(separator: ", ")) and \(last)"
}

extension String {
    /// Text of a server in one short line, without characters that change how the rest is shown.
    func printable(limit: Int = 500) -> String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(limit).map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: " "
            default: scalar
            }
        })).split(separator: " ").joined(separator: " ") + (unicodeScalars.count > limit ? "…" : "")
    }

    /// Two names of SQLite are the same if only the capitals of ASCII change.
    var folded: String { String(decoding: utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }, as: UTF8.self) }

    var asIdentifier: String { SQLDialect.sqlite.quotedIdentifier(self) }

    /// Without what must never be shown, in case that a server repeats it.
    func hiding(_ secrets: [String?]) -> String {
        secrets.compactMap(\.self).filter { $0.count > 3 }.reduce(self) { $0.replacing($1, with: "…") }
    }
}

extension DBError {
    /// The same error with one more sentence for people.
    func adding(_ text: String) -> DBError {
        func joined(_ message: String) -> String { message + (message.hasSuffix(".") ? " " : ". ") + text }
        switch self {
        case .server(var error):
            error.message = joined(error.message)
            return .server(error)
        case .connection(let message): return .connection(joined(message))
        case .timeout(let message): return .timeout(joined(message))
        case .unsupported(let message): return .unsupported(joined(message))
        case .conflict(let message): return .conflict(joined(message))
        case .file(let message): return .file(joined(message))
        case .protocolViolation(let message): return .protocolViolation(joined(message))
        case .authentication, .tls, .tunnel, .outcomeUnknown, .syntax, .cancelled: return self
        }
    }
}

extension Error {
    var asDBError: DBError { self as? DBError ?? (self is CancellationError ? .cancelled : .protocolViolation("The server sent an answer that this app cannot read.")) }
}
