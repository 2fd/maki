import Foundation

/// Checks a `WHERE` body typed by the user, so that it stays inside the parentheses that wrap it (DAT-3).
/// It is a guard against slips, not a sandbox: read-only sessions are enforced by the server.
struct RawFilter {
    /// What a dialect has besides strings in single quotes, names in double quotes, and `--` and `/* */` comments.
    struct Syntax {
        /// `# comment`
        var hasHashComments = false
        /// A backslash escapes the next character, in single and in double quotes.
        var stringsHaveBackslashes = false
        /// `` `name` ``
        var hasBacktickNames = false
        /// `` `na\`me` ``
        var namesHaveBackslashes = false
        /// `[name]`, which ends at the first bracket.
        var hasBracketNames = false
        /// `'''…'''` and `"""…"""`, and two quotes in a row are not an escape. A raw string, `r'…'`, ends in the same place as any other.
        var hasTripleQuotes = false
        /// `E'…'`
        var hasEscapeStrings = false
        /// `$tag$…$tag$`
        var hasDollarQuotes = false
        /// Strings separated by a line break are one, and the second one keeps the rules of the first.
        var joinsStringsAcrossLines = false
        /// What starts the name of a parameter. Nobody gives it a value, and in SQLite a parameter can have brackets in its name.
        var parameterMarks: Set<Unicode.Scalar> = []
    }

    private let text: Scalars
    private let syntax: Syntax
    private var index: Int

    /// The body without a leading `WHERE`, or `nil` when it is empty.
    static func validated(_ text: String, dialect: SQLDialect) throws -> String? {
        let whole = text.scalars
        var body = whole.trimmingBlanks()
        if body.count > 5, String(body.prefix(5)).lowercased() == "where", body[body.startIndex + 5].isBlank || body[body.startIndex + 5] == "(" {
            body = body.dropFirst(5).trimmingBlanks()
        }
        guard !body.isEmpty else { return nil }
        var filter = RawFilter(text: whole[..<body.endIndex], syntax: dialect.writer.filterSyntax, index: body.startIndex)
        try filter.validate()
        return String(body)
    }

    private init(text: Scalars, syntax: Syntax, index: Int) { self.text = text; self.syntax = syntax; self.index = index }

    private mutating func validate() throws {
        var openings: [Int] = []
        while index < text.endIndex {
            let start = index
            switch text[index] {
            case "(":
                openings.append(index)
            case ")":
                guard openings.popLast() != nil else { throw problem("There is a “)” without its “(”.", at: start) }
            case ";":
                throw problem("A filter cannot contain “;”.", at: start)
            case "\0":
                throw problem("A filter cannot contain a zero byte.", at: start)
            case "#" where syntax.hasHashComments, "-" where peek(1) == "-", "/" where peek(1) == "*":
                // A comment could hide the closing parenthesis, and MySQL runs `/*! … */`.
                throw problem("A filter cannot contain comments.", at: start)
            case "'":
                try skipString(closedBy: "'", hasBackslashes: syntax.stringsHaveBackslashes || isEscapeString(at: start))
                continue
            case "\"":
                try skipString(closedBy: "\"", hasBackslashes: syntax.stringsHaveBackslashes)
                continue
            case "`" where syntax.hasBacktickNames:
                try skipString(closedBy: "`", hasBackslashes: syntax.namesHaveBackslashes)
                continue
            case "[" where syntax.hasBracketNames:
                guard let end = text[index...].firstIndex(of: "]") else { throw problem("A quote is not closed.", at: start) }
                index = end
            case let mark where syntax.parameterMarks.contains(mark) && !isIdentifierPart(before: start):
                throw problem("A filter cannot have parameters. Write the value instead of “\(mark)”.", at: start)
            case "$" where syntax.hasDollarQuotes && !isIdentifierPart(before: start):
                try skipDollarQuote()
                continue
            default:
                break
            }
            index += 1
        }
        if let opening = openings.last { throw problem("There is a “(” without its “)”.", at: opening) }
    }

    private func peek(_ distance: Int) -> Unicode.Scalar? { index + distance < text.endIndex ? text[index + distance] : nil }

    /// `E'…'`, but not the end of a type name as in `date'2026-01-01'`.
    private func isEscapeString(at quote: Int) -> Bool {
        syntax.hasEscapeStrings && quote > text.startIndex && (text[quote - 1] == "e" || text[quote - 1] == "E") && !isIdentifierPart(before: quote - 1)
    }

    private func isIdentifierPart(before position: Int) -> Bool {
        guard position > text.startIndex else { return false }
        let scalar = text[position - 1]
        return scalar.isASCIIAlphanumeric || scalar == "_" || scalar == "$" || !scalar.isASCII
    }

    private mutating func skipString(closedBy quote: Unicode.Scalar, hasBackslashes: Bool) throws {
        let start = index
        let isTriple = syntax.hasTripleQuotes && quote != "`" && peek(1) == quote && peek(2) == quote
        index += isTriple ? 3 : 1
        while index < text.endIndex {
            if text[index] == "\\", hasBackslashes {
                index += 2
            } else if text[index] != quote {
                index += 1
            } else if isTriple {
                if peek(1) == quote, peek(2) == quote {
                    index += 3
                    return
                }
                index += 1
            } else if peek(1) == quote, !syntax.hasTripleQuotes {
                index += 2
            } else {
                index += 1
                guard hasBackslashes, syntax.joinsStringsAcrossLines, let next = continuation() else { return }
                index = next + 1
            }
        }
        throw problem("A quote is not closed.", at: start)
    }

    private func continuation() -> Int? {
        guard let next = text[index...].firstIndex(where: { !$0.isBlank }), text[next] == "'", text[index..<next].contains(where: { $0 == "\n" || $0 == "\r" })
        else { return nil }
        return next
    }

    /// `$$…$$` or `$tag$…$tag$`. A `$` that starts no quote, as in `$1`, is skipped.
    private mutating func skipDollarQuote() throws {
        let start = index
        guard let tagEnd = text[(start + 1)...].firstIndex(where: { !$0.isASCIIAlphanumeric && $0 != "_" && $0.isASCII }), text[tagEnd] == "$",
              !text[start + 1].isASCIIDigit else {
            index += 1
            return
        }
        let tag = text[start...tagEnd]
        index = tagEnd + 1
        while index < text.endIndex {
            if text[index] == "$", text[index...].starts(with: tag) {
                index += tag.count
                return
            }
            index += 1
        }
        throw problem("A “$” quote is not closed.", at: start)
    }

    private func problem(_ message: String, at position: Int) -> DBError {
        .syntax(message: message, position: String(text[..<position]).utf16.count)
    }
}
