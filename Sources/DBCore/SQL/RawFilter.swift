import Foundation

/// Checks a `WHERE` body typed by the user, so that it stays inside the parentheses that wrap it (DAT-3).
/// It is a guard against slips, not a sandbox: read-only sessions are enforced by the server.
struct RawFilter {
    private let text: Scalars
    private let dialect: SQLDialect
    private var index: Int

    /// The body without a leading `WHERE`, or `nil` when it is empty.
    static func validated(_ text: String, dialect: SQLDialect) throws -> String? {
        let whole = text.scalars
        var body = whole.trimmingBlanks()
        if body.count > 5, String(body.prefix(5)).lowercased() == "where", body[body.startIndex + 5].isBlank || body[body.startIndex + 5] == "(" {
            body = body.dropFirst(5).trimmingBlanks()
        }
        guard !body.isEmpty else { return nil }
        var filter = RawFilter(text: whole[..<body.endIndex], dialect: dialect, index: body.startIndex)
        try filter.validate()
        return String(body)
    }

    private init(text: Scalars, dialect: SQLDialect, index: Int) { self.text = text; self.dialect = dialect; self.index = index }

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
            case "#" where dialect == .mysql, "-" where peek(1) == "-", "/" where peek(1) == "*":
                // A comment could hide the closing parenthesis, and MySQL runs `/*! … */`.
                throw problem("A filter cannot contain comments.", at: start)
            case "'":
                try skipString(closedBy: "'", hasBackslashes: dialect == .mysql || isEscapeString(at: start))
                continue
            case "\"":
                try skipString(closedBy: "\"", hasBackslashes: dialect == .mysql)
                continue
            case "`" where dialect == .mysql:
                try skipString(closedBy: "`", hasBackslashes: false)
                continue
            case "$" where dialect == .postgres && !isIdentifierPart(before: start):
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
        quote > text.startIndex && (text[quote - 1] == "e" || text[quote - 1] == "E") && !isIdentifierPart(before: quote - 1)
    }

    private func isIdentifierPart(before position: Int) -> Bool {
        guard position > text.startIndex else { return false }
        let scalar = text[position - 1]
        return scalar.isASCIIAlphanumeric || scalar == "_" || scalar == "$" || !scalar.isASCII
    }

    private mutating func skipString(closedBy quote: Unicode.Scalar, hasBackslashes: Bool) throws {
        let start = index
        index += 1
        while index < text.endIndex {
            if text[index] == "\\", hasBackslashes {
                index += 2
            } else if text[index] != quote {
                index += 1
            } else if peek(1) == quote {
                index += 2
            } else {
                index += 1
                guard hasBackslashes, dialect == .postgres, let next = continuation() else { return }
                index = next + 1
            }
        }
        throw problem("A quote is not closed.", at: start)
    }

    /// Postgres joins strings separated by a line break, and the second one keeps the rules of the first.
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
