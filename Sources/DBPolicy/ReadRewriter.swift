import CMakiSQL
import DBCore
import DBLanguage

/// Writes the SQL of an agent again, so that a server only gets text that this app made (RO-9). The rules are in `Rust/maki-sql/src/rewrite.rs`.
///
/// It is a second reader, by other people, of what `StatementPolicy` allowed: a trick has to work in both. `StatementPolicy` has to see the result too,
/// because this one knows nothing about functions.
public enum ReadRewriter {
    /// Each text is a sentence for the agent.
    public enum Refusal: Error, Sendable, Hashable {
        /// The library does not understand it. The server could.
        case unreadable(String)
        case notARead(String)
        /// What was written is not the same. With the piece that changed, if it is known.
        case unstable(String?)
    }

    /// The other engines have no text to write again: what runs is made from what was checked (RO-7).
    public static func applies(to engine: Engine) -> Bool { language(of: engine) != nil }

    /// The same query without its comments and hints. `text` is a statement of an engine to which this applies.
    public static func rewritten(_ text: String, engine: Engine) throws(Refusal) -> String {
        guard let language = language(of: engine), let dialect = dialect(of: engine) else { throw .unreadable("\(engine.displayName) has no SQL.") }
        let tokens = SQLLexer.tokenize(text, dialect: dialect)
        // They are not queries, and the library loses parts of them. `StatementPolicy` has a whole list of each one, so what it reads is what they are.
        if let head = tokens.first(where: { !$0.isTrivia })?.keyword, commands.contains(head) { return withoutComments(tokens) }
        var text = text
        let answer = text.withUTF8 { maki_sql_rewrite(language, $0.baseAddress, $0.count) }
        defer { maki_sql_free(answer) }
        let result = String(decoding: UnsafeBufferPointer(start: answer.bytes, count: answer.count), as: UTF8.self)
        switch answer.outcome {
        case 0:
            if let piece = Self.change(from: tokens, to: SQLLexer.tokenize(result, dialect: dialect), dialect) { throw .unstable(printable(piece)) }
            return result
        case 1: throw .unreadable(result)
        case 2: throw .notARead(result)
        case 3: throw .unstable(nil)
        default: throw .unreadable("The statement could not be checked.")
        }
    }

    /// What the agent wrote in comments, in order and without their marks, for the user: the rewritten text does not have them. Hints are left out.
    public static func comments(in text: String, engine: Engine) -> [String] {
        guard let dialect = dialect(of: engine) else { return [] }
        return SQLLexer.tokenize(text, dialect: dialect).compactMap { token in
            let content: Substring
            switch token.kind {
            case .lineComment: content = token.text.drop { "-#/ ".contains($0) }
            case .blockComment where !token.text.hasPrefix("/*+"): content = token.text.dropFirst(2).dropLast(token.text.hasSuffix("*/") ? 2 : 0)
            default: return nil
            }
            return content.contains { !$0.isWhitespace } ? String(content) : nil
        }
    }

    /// What the library may leave out or write in another way, without a change in what the query means.
    private static let mayGo: Set<String> = [";", "as", "next"], mayCome: Set<String> = ["as", "first", "(", ")"]

    /// The first piece that is only in one of the two texts, or `nil`. The library reads some things in its own way and is happy with the result: it
    /// writes the number `0x1F` of SQLite as the bytes `X'1F'`. So this counts every word, name, text, number and symbol with the lexer of this app.
    private static func change(from old: [SQLToken], to new: [SQLToken], _ dialect: SQLDialect) -> String? {
        let before = pieces(of: old, dialect), after = pieces(of: new, dialect)
        func isMissing(_ piece: String, in others: [String: Int], _ count: Int) -> Bool { count > others[piece, default: 0] }
        return before.first { isMissing($0.key, in: after, $0.value) && !mayGo.contains($0.key) }?.key
            ?? after.first { isMissing($0.key, in: before, $0.value) && !mayCome.contains($0.key) }?.key
    }

    private static func pieces(of tokens: [SQLToken], _ dialect: SQLDialect) -> [String: Int] {
        var pieces: [String: Int] = [:]
        for token in tokens where !token.isTrivia {
            switch token.kind {
            case .word: pieces[token.text.lowercasedASCII, default: 0] += 1
            // `r'x'` and `R'x'`. What is between the quotes has to be the same.
            case .string, .bitString:
                let start = token.text.firstIndex { "'\"$".contains($0) } ?? token.text.startIndex
                pieces[token.text[..<start].lowercased() + token.text[start...], default: 0] += 1
            // In BigQuery, `a.b` is the same as `a`.`b`.
            case .quotedIdentifier where dialect == .bigquery:
                let parts = token.text.dropFirst().dropLast().split(separator: ".", omittingEmptySubsequences: false)
                for part in parts { pieces["`\(part)`", default: 0] += 1 }
                pieces[".", default: 0] += parts.count - 1
            // Elsewhere it can be an operator that somebody made.
            case .operator where dialect == .sqlite && token.text == "==": pieces["=", default: 0] += 1
            default: pieces[token.text, default: 0] += 1
            }
        }
        return pieces.filter { $0.value > 0 }
    }

    private static let commands: Set<String> = ["SHOW", "DESCRIBE", "DESC", "PRAGMA"]

    /// The same tokens, with a space where there was a comment or a blank.
    private static func withoutComments(_ tokens: [SQLToken]) -> String {
        tokens.split(whereSeparator: \.isTrivia).map { $0.map(\.text).joined() }.joined(separator: " ")
    }

    private static func dialect(of engine: Engine) -> SQLDialect? {
        switch engine {
        case .postgres: .postgres
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .bigquery: .bigquery
        case .redis, .memcached, .mongodb: nil
        }
    }

    private static func language(of engine: Engine) -> Int32? {
        switch engine {
        case .postgres: 0
        case .mysql: 1
        case .sqlite: 2
        case .bigquery: 3
        case .redis, .memcached, .mongodb: nil
        }
    }
}
