import DBCore

/// A read of SQLite, written again from the tokens that this app checked, for a server that splits what it gets by itself (D1). A splitter
/// with a mistake could take a part of a string, or of a comment, for one more statement.
///
/// The text has no comments, no line breaks between tokens and not one semicolon. The strings that could confuse a splitter go apart, as
/// parameters, and what cannot go apart is refused. The meaning is the same, except for the name of a column that was one of those strings.
public struct PlainSQLiteStatement: Sendable, Hashable {
    public let text: String
    /// The values of `?1`, `?2`…, in order.
    public let parameters: [String]

    /// Throws `DBError.unsupported`, with a message for people, if there is no such text. It is not a policy: `DBPolicy` says before whether
    /// the statement only reads.
    /// - Parameter statement: One statement. A semicolon at its end does not matter.
    public init(_ statement: String) throws {
        let all = SQLLexer.tokenize(statement, dialect: .sqlite)
        guard all.allSatisfy({ $0.defect == nil }) else { throw Self.refusal("it has text that not every SQLite reads in the same way") }
        let ending = all.lastIndex { !$0.isTrivia && !$0.isSymbol(";") }
        guard let start = all.firstIndex(where: { !$0.isTrivia && !$0.isSymbol(";") }), let ending else { throw Self.refusal("it is empty") }
        let tokens = all[start...ending]

        let code = tokens.filter { !$0.isTrivia }
        let hasOwnParameters = code.contains { $0.kind == .parameter }
        var text = "", parameters: [String] = [], position = 0
        for token in tokens {
            guard !token.isTrivia else {
                if text.utf8.last != UInt8(ascii: " ") { text += " " }
                continue
            }
            defer { position += 1 }
            if token.isSymbol(";") { throw Self.refusal("it has a semicolon between two pieces of code") }
            guard token.isConfusing else {
                text += token.text
                continue
            }
            guard token.kind == .string else {
                throw Self.refusal("the name \(token.quotedText.forDisplay) has a semicolon or the marks of a comment. If it is a text, write it in single quotes")
            }
            guard Self.isValue(at: position, of: code) else { throw Self.refusal("the string \(token.text.forDisplay) is used as a name, and it has a semicolon or the marks of a comment") }
            guard !hasOwnParameters else { throw Self.refusal("it has parameters, and also a string with a semicolon or the marks of a comment") }
            parameters.append(token.quotedText)
            text += "?\(parameters.count)"
        }
        self.text = text
        self.parameters = parameters
    }

    private static func refusal(_ reason: String) -> DBError { .unsupported("This statement cannot be sent to the server in a safe way: \(reason).") }

    /// Whether a parameter can take the place of a string. SQLite also takes strings for names, as in `FROM 'a'` and `1 AS 'a'`. The places
    /// that look the same, as in `USING ('a')`, are errors of the server with a parameter in them, and nothing worse.
    private static func isValue(at index: Int, of code: [SQLToken]) -> Bool {
        guard index > 0, code[0].keyword != "PRAGMA" else { return false }
        if index + 1 < code.count, code[index + 1].isSymbol("(") || code[index + 1].isSymbol(".") { return false }
        let previous = code[index - 1]
        return switch previous.kind {
        case .operator: true
        case .punctuation: previous.isSymbol("(") || previous.isSymbol(",")
        case .word: !(index > 1 && code[index - 2].isSymbol(".")) && wordsBeforeValue.contains(previous.keyword ?? "")
        default: false
        }
    }

    private static let wordsBeforeValue: Set = [
        "SELECT", "DISTINCT", "ALL", "WHERE", "HAVING", "ON", "AND", "OR", "NOT", "LIKE", "GLOB", "MATCH", "REGEXP", "ESCAPE", "BETWEEN", "IS", "CASE", "WHEN",
        "THEN", "ELSE", "LIMIT", "OFFSET", "BY",
    ]
}

private extension SQLToken {
    /// It has something inside that means the end of a statement, or a comment, outside of quotes.
    var isConfusing: Bool {
        guard kind == .string || kind == .quotedIdentifier else { return false }
        // By bytes: a dash with an accent on it is one character for Swift.
        return text.utf8.contains(UInt8(ascii: ";")) || zip(text.utf8, text.utf8.dropFirst()).contains { Self.marks.contains([$0, $1]) }
    }

    private static let marks: Set<[UInt8]> = [Array("--".utf8), Array("/*".utf8), Array("*/".utf8)]
}
