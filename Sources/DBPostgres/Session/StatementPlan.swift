import DBCore
import DBLanguage

/// How a text typed by the user is sent: one request per statement, like psql. A failure then keeps the effects of the statements
/// before it, and `VACUUM` or `CREATE INDEX CONCURRENTLY` work next to other statements.
struct StatementPlan {
    struct Piece {
        var text: String
        /// UTF-16 offset in the whole text.
        var offset: Int
        /// Cancelling it halfway, to skip rows that nobody will see, undoes nothing.
        var isPlainRead: Bool
        /// `COPY` from or to the client, which would leave the server waiting for data.
        var isClientCopy: Bool
        /// It changes the session for the statements after it, which a pooler can send to another one.
        var changesSession = false
    }

    let pieces: [Piece]
    /// False when the text goes whole because of a doubt about it. Then the pieces say nothing about what it has.
    let isExact: Bool

    /// - Parameter isLexerExact: Whether the server reads backslashes and odd characters the way the lexer does. `false` sends anything
    ///   doubtful whole.
    init(_ text: String, isLexerExact: Bool) {
        let tokens = SQLLexer.tokenize(text, dialect: .postgres)
        let statements = StatementSplitter.split(text, language: .sql(.postgres))
        // With any doubt about where a string ends, a wrong cut could run half a string as a statement. The server gets the text
        // whole and runs it as one transaction. `ambiguous` is only about servers for which the lexer is not exact.
        guard isLexerExact, tokens.allSatisfy({ $0.defect == nil || $0.defect == .ambiguous }) else {
            pieces = statements.isEmpty ? [] : [Piece(text: text, offset: 0, isPlainRead: false, isClientCopy: false)]
            isExact = false
            return
        }
        isExact = true
        var rest = tokens[...]
        pieces = statements.map { statement in
            rest = rest.drop { $0.range.lowerBound < statement.range.lowerBound }
            let own = rest.prefix { $0.range.upperBound <= statement.range.upperBound }.filter { !$0.isTrivia }
            return Piece(text: statement.text, offset: statement.range.lowerBound, isPlainRead: Self.isPlainRead(own),
                         isClientCopy: Self.isClientCopy(own), changesSession: Self.changesSession(own))
        }
    }

    // MARK: Reading the tokens

    /// True for queries that write nothing and only call built-in functions without side effects. When in doubt, false: the
    /// session then reads the result to its end. A view that calls a function with side effects is not detected.
    private static func isPlainRead(_ tokens: [SQLToken]) -> Bool {
        guard let first = tokens.first(where: { !$0.isSymbol("(") })?.keyword, ["SELECT", "WITH", "TABLE", "VALUES"].contains(first) else { return false }
        for (index, token) in tokens.enumerated() {
            if let keyword = token.keyword, ["INSERT", "UPDATE", "DELETE", "MERGE", "INTO"].contains(keyword) { return false }
            guard token.isSymbol("("), index > 0 else { continue }
            let previous = tokens[index - 1]
            guard let word = previous.keyword else {
                if previous.kind == .quotedIdentifier { return false }
                continue
            }
            // `other.count(` is not the built-in one.
            guard index < 2 || !tokens[index - 2].isSymbol("."), harmlessBeforeParenthesis.contains(word) else { return false }
        }
        return true
    }

    private static func changesSession(_ tokens: [SQLToken]) -> Bool {
        let words = tokens.prefix(4).map(\.keyword)
        guard words.count > 1 else { return false }
        return switch words[0] {
        // The rest of `SET` only lasts for a transaction.
        case "SET": !["LOCAL", "TRANSACTION", "CONSTRAINTS"].contains(words[1])
        case "PREPARE": words[1] != "TRANSACTION"
        case "LISTEN": true
        case "CREATE": ["TEMP", "TEMPORARY"].contains(words.dropFirst().first { !["OR", "REPLACE", "GLOBAL", "LOCAL"].contains($0) })
        default: false
        }
    }

    private static func isClientCopy(_ tokens: [SQLToken]) -> Bool {
        guard tokens.first?.keyword == "COPY" else { return false }
        var depth = 0
        for (token, next) in zip(tokens, tokens.dropFirst()) {
            if token.isSymbol("(") { depth += 1 } else if token.isSymbol(")") { depth -= 1 }
            if depth == 0, let word = token.keyword, word == "FROM" || word == "TO", let place = next.keyword, place == "STDIN" || place == "STDOUT" { return true }
        }
        return false
    }

    /// Words of the grammar, types with a length, and built-in functions that only compute.
    private static let harmlessBeforeParenthesis: Set<String> = Set("""
        SELECT DISTINCT ON ALL ANY SOME FROM LATERAL JOIN USING WHERE AND OR NOT IN EXISTS LIKE ILIKE BETWEEN IS BY HAVING LIMIT OFFSET \
        UNION INTERSECT EXCEPT AS CASE WHEN THEN ELSE OVER FILTER GROUP WITHIN ROWS RANGE VALUES ARRAY ROW CAST SETS CUBE ROLLUP MATERIALIZED \
        VARCHAR CHAR BPCHAR CHARACTER VARYING NUMERIC DECIMAL TIMESTAMP TIMESTAMPTZ TIME INTERVAL BIT \
        COUNT SUM AVG MIN MAX STDDEV VARIANCE BOOL_AND BOOL_OR EVERY STRING_AGG ARRAY_AGG JSON_AGG JSONB_AGG JSON_OBJECT_AGG \
        JSONB_OBJECT_AGG PERCENTILE_CONT PERCENTILE_DISC MODE ROW_NUMBER RANK DENSE_RANK PERCENT_RANK NTILE LAG LEAD FIRST_VALUE LAST_VALUE \
        COALESCE NULLIF GREATEST LEAST ABS CEIL CEILING FLOOR ROUND TRUNC MOD POWER SQRT EXP LN LOG SIGN RANDOM \
        LENGTH CHAR_LENGTH OCTET_LENGTH LOWER UPPER INITCAP TRIM LTRIM RTRIM BTRIM LPAD RPAD LEFT RIGHT SUBSTRING SUBSTR POSITION STRPOS \
        REPLACE TRANSLATE REVERSE REPEAT CONCAT CONCAT_WS FORMAT SPLIT_PART MD5 ENCODE DECODE REGEXP_REPLACE REGEXP_MATCHES STRING_TO_ARRAY \
        ARRAY_TO_STRING ARRAY_LENGTH CARDINALITY UNNEST GENERATE_SERIES \
        NOW DATE_TRUNC DATE_PART EXTRACT AGE TO_CHAR TO_DATE TO_TIMESTAMP TO_NUMBER MAKE_DATE MAKE_INTERVAL DATE_BIN \
        TO_JSON TO_JSONB ROW_TO_JSON JSON_BUILD_OBJECT JSONB_BUILD_OBJECT JSON_BUILD_ARRAY JSONB_BUILD_ARRAY JSONB_ARRAY_ELEMENTS \
        JSONB_ARRAY_ELEMENTS_TEXT JSONB_EACH JSONB_EACH_TEXT JSONB_OBJECT_KEYS JSONB_ARRAY_LENGTH JSONB_EXTRACT_PATH_TEXT
        """.split(separator: " ").map(String.init))
}
