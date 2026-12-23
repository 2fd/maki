import DBCore
import DBLanguage
import Foundation

/// The code of a MySQL statement: its tokens without blanks and comments, and with what its executable comments have inside.
struct StatementCode {
    struct Token {
        let token: SQLToken
        /// UTF-16 offsets in the whole text.
        let range: Range<Int>
        var keyword: String? { token.keyword }
        func isSymbol(_ symbol: String) -> Bool { token.isSymbol(symbol) }
    }

    private(set) var tokens: [Token] = []
    /// Nothing was left aside because it never ends or because no server runs it.
    private var isWhole = true
    /// It has some that are not version comments. The server writes none around its definitions.
    private var hasComments = false
    /// The client program can read one of them as code, and run what it has.
    private var hasUnclearComments = false

    init(_ text: String) { read(text, offset: 0, nesting: 0) }

    /// `/*!50003 CREATE */`, `/*M! … */`. It can have another one inside, but no server accepts a third level.
    private mutating func read(_ text: String, offset: Int, nesting: Int) {
        for token in SQLLexer.tokenize(text, dialect: .mysql) {
            isWhole = isWhole && token.defect != .unterminated
            guard !token.isTrivia else {
                if token.kind != .whitespace { note(comment: token.text.unicodeScalars, isInside: nesting > 0) }
                continue
            }
            guard token.kind == .executableComment, nesting < 2 else {
                tokens.append(Token(token: token, range: (token.range.lowerBound + offset)..<(token.range.upperBound + offset)))
                continue
            }
            // Scalars, because a character can have more than one.
            let body = token.text.unicodeScalars.drop { $0 != "!" }.dropFirst()
            let version = body.prefix(6).prefix { ("0"..."9").contains($0) }
            // Higher than the version of any server: `mariadb-dump` writes such a comment for its own client.
            guard !version.starts(with: "99999".unicodeScalars) else { isWhole = false; continue }
            let code = String(body.dropFirst(version.count)), length = code.utf16.count
            let isClosed = token.defect != .unterminated
            read(String(code.unicodeScalars.dropLast(isClosed ? 2 : 0)), offset: offset + token.range.upperBound - length, nesting: nesting + 1)
        }
    }

    /// - Parameter isInside: Of a version comment. After one like this, the client does not know where the version comment ends.
    private mutating func note(comment: String.UnicodeScalarView, isInside: Bool) {
        // Since 5.7 the client keeps the hints for the optimizer, and looks for its own commands there. The ones of a view stay in its definition.
        guard !comment.starts(with: "/*+".unicodeScalars) else { return hasUnclearComments = hasUnclearComments || !Self.isHint(comment) }
        hasComments = true
        // For the server, any control character can follow the two hyphens. For the client, only a blank.
        let isOdd = comment.starts(with: "--".unicodeScalars) && comment.dropFirst(2).first.map { !$0.properties.isWhitespace || $0.value > 0x20 } ?? false
        hasUnclearComments = hasUnclearComments || isInside || isOdd
    }

    /// `` /*+ NO_MERGE(`a`) */ ``, with nothing that ends a statement or starts something else.
    private static func isHint(_ comment: String.UnicodeScalarView) -> Bool {
        guard comment.count >= 5, comment.suffix(2).elementsEqual("*/".unicodeScalars) else { return false }
        var isInName = false
        for scalar in comment.dropFirst(3).dropLast(2) {
            if scalar == "`" { isInName.toggle(); continue }
            let isPlain = scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || " \t\r\n_@(),.=%".unicodeScalars.contains(scalar))
            guard isInName ? scalar != "\\" : isPlain else { return false }
        }
        return !isInName
    }

    // MARK: Trust

    /// Whether the text is one statement that the server and its client program read in the same way. The definitions of a dump come
    /// from the server, and whoever restores the file with `mysql` runs its commands: a backslash outside quotes is one, as in `\! ls`.
    /// - Parameters:
    ///   - sqlMode: The one that the statement is written for.
    ///   - hasBody: It can have semicolons, because the file changes the delimiter for it.
    static func isOneStatement(_ text: String, sqlMode: String, hasBody: Bool) -> Bool {
        // The lexer takes a backslash inside a string as an escape. When it is not one, any other character in its place is the same.
        let withoutEscapes = { StatementCode(String(String.UnicodeScalarView(text.unicodeScalars.map { $0 == "\\" ? "_" : $0 }))) }
        let mode = sqlMode.uppercased()
        let code = mode.contains("NO_BACKSLASH_ESCAPES") ? withoutEscapes() : StatementCode(text)
        // Then it is an escape between some quotes and not between others. When no quote depends on it, it does not matter.
        if mode.contains("ANSI_QUOTES"), text.utf8.contains(UInt8(ascii: "\"")), text.utf8.contains(UInt8(ascii: "\\")) {
            guard code.tokens.map(\.range) == withoutEscapes().tokens.map(\.range) else { return false }
        }
        guard code.isWhole, !code.hasUnclearComments, hasBody || !code.hasComments, code.tokens.first?.keyword == "CREATE" else { return false }
        let units = Array(text.utf16), backslash = UInt16(UInt8(ascii: "\\"))
        return code.tokens.allSatisfy { token in
            guard hasBody || !token.isSymbol(";") else { return false }
            switch token.token.kind {
            case .string, .quotedIdentifier, .variable: return true
            // `\N` is NULL in MySQL 5.7, for the server and for the client.
            default:
                return !units[token.range].contains(backslash) || (hasBody && units[token.range.lowerBound...].starts(with: Array("\\N".utf16)))
            }
        }
    }
}
