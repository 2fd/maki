import DBCore
import DBLanguage
import Testing

/// There is no BigQuery to ask. The expected pieces come from its documentation:
/// https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/lexical
@Suite struct BigQueryLexerTests {
    @Test(arguments: [
        #"'it\'s'"#, #""a\"b""#, "''", #""""#, "'''a'b''c\n'''", "\"\"\"a\"b\nc\"\"\"", "''''''", #"r'a\'b'"#, #"R"\d+""#, #"b'\x00'"#, #"rb'\''"#, #"bR"\"""#, "br'''\n'''", #"'\\'"#, #"'''\''''"#,
        "'a;b'", "'-- a'", "'# a'", "'/* a'", "\"`\"",
    ])
    func aStringIsOnePiece(_ literal: String) {
        let tokens = significant("SELECT \(literal), 1", .bigquery)
        #expect(tokens.map(\.text) == ["SELECT", literal, ",", "1"], "\(tokens.map(\.text))")
        #expect(tokens[1].kind == .string && tokens[1].defect == nil)
    }

    @Test func twoQuotesAreNotAnEscape() {
        #expect(pieces("SELECT 'a''b'", .bigquery) == ["SELECT", "'a'", "'b'"])
        // In MySQL this is one string. Here a text of several lines starts, and takes the rest.
        let tokens = significant("SELECT 'a''''b', EXTERNAL_QUERY('c', 'd')", .bigquery)
        #expect(tokens.map(\.text) == ["SELECT", "'a'", "'''b', EXTERNAL_QUERY('c', 'd')"] && tokens.last?.defect == .unterminated)
        #expect(pieces("SELECT ''''a''''", .bigquery).count == 3)
    }

    @Test func aStringOfOneLineEndsWithIt() {
        let tokens = significant("SELECT 'a\n, DROP", .bigquery)
        #expect(tokens.map(\.text) == ["SELECT", "'a", ",", "DROP"] && tokens[1].defect == .unterminated)
        #expect(significant(#"SELECT 'a\"#, .bigquery).last?.defect == .unterminated)
    }

    @Test func aPrefixIsOnlyOneRightBeforeTheQuote() {
        #expect(pieces("numb'a' r 'b' bb'c' rr'd' x'e'", .bigquery) == ["numb", "'a'", "r", "'b'", "bb", "'c'", "rr", "'d'", "x", "'e'"])
    }

    @Test func readsNamesBetweenBackticks() {
        let tokens = significant(#"SELECT `a\`b`, `my-project.sales.orders-2026`, `\x45XTERNAL\u005fQUERY`, `\101\U00000042\n` FROM t"#, .bigquery)
        #expect(tokens.allSatisfy { $0.defect == nil })
        #expect(tokens.filter { $0.kind == .quotedIdentifier }.map { $0.name(in: .bigquery) } == ["a`b", "my-project.sales.orders-2026", "EXTERNAL_QUERY", "AB\n"])
        for text in ["``", #"`\q`"#, #"`\x4`"#, #"`\uD800`"#, #"`\UFFFFFFFF`"#, #"`\9`"#, #"`\400`"#] {
            let token = SQLLexer.tokenize(text, dialect: .bigquery)[0]
            #expect(token.kind == .quotedIdentifier && token.text == text && token.defect == .malformed, "\(text)")
        }
        #expect(significant("SELECT `a\nb`", .bigquery)[1].defect == .unterminated)
    }

    @Test func readsComments() {
        #expect(pieces("SELECT 1 # a'\n-- b\"\r\n/* c /* d */ --e\n#", .bigquery) == ["SELECT", "1", "# a'", "-- b\"", "/* c /* d */", "--e", "#"])
        #expect(pieces("a--b\nc", .bigquery) == ["a", "--b", "c"])
        // Nobody says whether a carriage return alone ends the comment, and what is after it could be code.
        let tokens = significant("SELECT 1 -- a\rFROM b\nWHERE c", .bigquery)
        #expect(tokens.map(\.text) == ["SELECT", "1", "-- a\rFROM b", "WHERE", "c"] && tokens[2].defect == .ambiguous)
        #expect(significant("SELECT 1 /* a", .bigquery).last?.defect == .unterminated)
    }

    @Test func readsParametersVariablesAndOperators() {
        #expect(pieces("@a @`b c` ? @@session.time_zone.x @@y a|>b||c=>d->e<<f>>g<=h!=i<>j += {k} [l]", .bigquery)
            == ["@a", "@`b c`", "?", "@@session.time_zone.x", "@@y", "a", "|>", "b", "||", "c", "=>", "d", "->", "e", "<<", "f", ">>", "g", "<=", "h", "!=", "i", "<>", "j", "+=", "{", "k", "}", "[", "l", "]"])
        #expect(kinds("@a @`b` ? @@c.d", .bigquery) == [.parameter, .parameter, .parameter, .variable])
        #expect(significant("@@", .bigquery)[0].defect == .malformed)
    }

    @Test func aPathCanHaveDashesDigitsAndReservedWords() {
        #expect(pieces("FROM my-project-2b.sales.2026_orders.select", .bigquery) == ["FROM", "my", "-", "project", "-", "2b", ".", "sales", ".", "2026_orders", ".", "select"])
        #expect(significant("FROM my-project-2b.sales.2026_orders, `a`.5b, f(x).0c", .bigquery).allSatisfy { $0.defect == nil })
        #expect(kinds("a.5b (a).5b a[0].5b", .bigquery).filter { $0 == .number }.count == 1)
        #expect(pieces("SELECT .5, 1.5, 5., 1e10, 1E-3, 0xAF, a-1.5, 5-2", .bigquery) == ["SELECT", ".5", ",", "1.5", ",", "5.", ",", "1e10", ",", "1E-3", ",", "0xAF", ",", "a", "-", "1.5", ",", "5", "-", "2"])
        #expect(significant("SELECT 1a", .bigquery)[1].defect == .malformed)
    }

    @Test func lettersAndBlanksOutsideOfASCIIAreMarked() {
        #expect(significant("SELECT größe FROM t", .bigquery)[1].defect == .malformed)
        #expect(significant("SELECT `größe`, 'ñ' FROM t", .bigquery).allSatisfy { $0.defect == nil })
        #expect(SQLLexer.tokenize("SELECT\u{A0}1", dialect: .bigquery).map(\.kind) == [.word, .whitespace, .number])
        #expect(SQLLexer.tokenize("SELECT\u{A0}1", dialect: .bigquery)[1].defect == .ambiguous)
        for text in ["$", "\\", "!", "\0"] { #expect(SQLLexer.tokenize(text, dialect: .bigquery)[0].defect == .malformed, "\(text)") }
    }
}

@Suite struct BigQuerySplitterTests {
    private func split(_ text: String) -> [String] { StatementSplitter.split(text, language: .sql(.bigquery)).map(\.text) }

    @Test func splitsPlainStatements() {
        #expect(split("SELECT ';' # ;\n; FROM t |> SET a = 1 |> WHERE CASE WHEN b THEN IF(c, 1, 2) ELSE 3 END = 1; SELECT `a;b`, \"\"\"c;\"\"\"").count == 3)
        #expect(split("SELECT IF(a, b, c), REPEAT('a', 3) FROM t; UPDATE t SET a = 1 WHERE b; COMMIT; SELECT 1").count == 4)
        #expect(split("CREATE TABLE t (a INT64); CREATE FUNCTION f(a INT64) AS (CASE a WHEN 1 THEN 2 END); SELECT 1").count == 3)
        #expect(split("SELECT t.begin, t.if FROM t; SELECT 2").count == 2)
    }

    @Test(arguments: [
        "BEGIN SELECT 1; SELECT 2; END",
        "BEGIN SELECT 1; EXCEPTION WHEN ERROR THEN SELECT @@error.message; RAISE; END",
        "BEGIN BEGIN SELECT 1; END; SELECT 2; END",
        "IF a > 1 THEN SELECT 1; ELSEIF b THEN SELECT IF(a, 1, 2); ELSE SELECT CASE WHEN c THEN 1 ELSE 2 END; END IF",
        "LOOP SELECT 1; IF TRUE THEN BREAK; END IF; END LOOP",
        "WHILE a < 5 DO SET a = a + 1; END WHILE",
        "REPEAT SET a = 1; SELECT a; UNTIL a = 1 END REPEAT",
        "FOR r IN (SELECT 1 AS a) DO SELECT r.a; END FOR",
        "CASE WHEN a THEN SELECT 1; WHEN b THEN SELECT 2; ELSE SELECT 3; END CASE",
        "outer_loop: LOOP inner_loop: LOOP BREAK outer_loop; END LOOP inner_loop; END LOOP outer_loop",
        "CREATE OR REPLACE PROCEDURE d.p(IN a INT64) BEGIN DECLARE b INT64; SELECT a; END",
        "CREATE PROCEDURE IF NOT EXISTS d.p() OPTIONS(strict_mode=TRUE) BEGIN BEGIN TRANSACTION; COMMIT TRANSACTION; END",
    ])
    func keepsABlockWhole(_ block: String) { #expect(split("\(block); SELECT 9") == [block, "SELECT 9"]) }

    /// BigQuery forgets everything between two requests.
    @Test(arguments: [
        "DECLARE a INT64 DEFAULT 1; SELECT a; SELECT a + 1", "SET @@dataset_id = 'd'; SELECT * FROM t", "CREATE TEMP FUNCTION f(a INT64) AS (a); SELECT f(1)", "CREATE OR REPLACE TEMPORARY TABLE t AS SELECT 1; SELECT * FROM t",
        "BEGIN TRANSACTION; DELETE FROM t WHERE a = 1; COMMIT TRANSACTION", "BEGIN; DELETE FROM t WHERE a = 1; COMMIT",
    ])
    func aScriptIsOnePiece(_ script: String) {
        #expect(split(script) == [script])
        #expect(split("SELECT 1; \(script)") == ["SELECT 1", script])
    }

    @Test func aBrokenScriptEnds() {
        for text in ["BEGIN", "END; END; SELECT 1", "IF IF IF", "BEGIN;", "CASE CASE END END END", "LOOP;;;;", "THEN; DO; ELSE", "a: b: c:"] { #expect(!split(text).isEmpty, "\(text)") }
        #expect(split("END; SELECT 1") == ["END", "SELECT 1"])
    }
}
