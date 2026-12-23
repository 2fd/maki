import DBCore
import DBLanguage
import Testing

@Suite struct PostgresLexerTests {
    @Test func classifiesABasicStatement() {
        let text = #"SELECT u."Full Name", $1::int, 1.5e3 FROM users u -- done"#
        #expect(pieces(text, .postgres) == ["SELECT", "u", ".", "\"Full Name\"", ",", "$1", "::", "int", ",", "1.5e3", "FROM", "users", "u", "-- done"])
        #expect(kinds(text, .postgres) == [.word, .word, .punctuation, .quotedIdentifier, .punctuation, .parameter, .operator, .word,
                                           .punctuation, .number, .word, .word, .word, .lineComment])
        #expect(significant(text, .postgres).allSatisfy { $0.defect == nil })
    }

    @Test func rangesAreUTF16() {
        let text = "SELECT '😀é' AS ñ"
        for token in SQLLexer.tokenize(text, dialect: .postgres) { #expect(slice(text, token.range) == token.text) }
        #expect(significant(text, .postgres)[1].range == 7..<12)
    }

    @Test func blockCommentsNest() {
        #expect(pieces("/* a /* b */ c */ SELECT", .postgres) == ["/* a /* b */ c */", "SELECT"])
        #expect(pieces("/*/ x */ y", .postgres) == ["/*/ x */", "y"])
        let open = significant("/* a /* b */ SELECT", .postgres)
        #expect(open.count == 1)
        #expect(open[0].defect == .unterminated)
    }

    @Test(arguments: [
        ("$$a;b$$", ["$$a;b$$"]),
        ("$f$ $$ $g$ $f$x", ["$f$ $$ $g$ $f$", "x"]),
        ("$a$ $a$b$a$", ["$a$ $a$", "b$a$"]),
        // `$` belongs to the word before it, so this is not a dollar quote.
        ("a$$b$$", ["a$$b$$"]),
        ("1$$b$$", ["1", "$$b$$"]),
        ("$1$$;$$", ["$1", "$$;$$"]),
        ("$é$'$é$", ["$é$'$é$"]),
    ]) func dollarQuotes(text: String, expected: [String]) {
        #expect(pieces(text, .postgres) == expected)
    }

    @Test func unmatchedDollarTagIsNotAQuote() {
        let tokens = significant("$tag 'x'", .postgres)
        #expect(tokens.map(\.text) == ["$", "tag", "'x'"])
        #expect(tokens[0].kind == .invalid)
        #expect(significant("$x$ abc", .postgres).map(\.defect) == [.unterminated])
    }

    @Test func backslashIsPlainInStandardStringsOnly() {
        #expect(pieces(#"'a\\' b"#, .postgres) == [#"'a\\'"#, "b"])
        #expect(pieces(#"E'a\' b' c"#, .postgres) == [#"E'a\' b'"#, "c"])
        #expect(pieces(#"e'a\\' b"#, .postgres) == [#"e'a\\'"#, "b"])
        #expect(pieces("'it''s'", .postgres) == ["'it''s'"])
        #expect(pieces(#"U&'d\0061t' U&"x" N'n'"#, .postgres) == [#"U&'d\0061t'"#, #"U&"x""#, "N'n'"])
        #expect(kinds(#"U&'x' U&"x" N'n' U & x"#, .postgres) == [.string, .quotedIdentifier, .string, .word, .operator, .word])
    }

    /// Redshift honours backslashes in plain strings, so where this one ends depends on the server.
    @Test func backslashBeforeAQuoteIsAmbiguousInStandardStrings() {
        #expect(significant(#"'a\'"#, .postgres).first?.defect == .ambiguous)
        #expect(significant(#"'a\\'"#, .postgres).first?.defect == nil)
        #expect(significant(#"'a\b'"#, .postgres).first?.defect == nil)
    }

    @Test func stringsContinueAcrossLines() {
        #expect(pieces("'a'\n  'b' x", .postgres) == ["'a'\n  'b'", "x"])
        #expect(pieces("'a' -- note\n'b'", .postgres) == ["'a' -- note\n'b'"])
        #expect(pieces("'a' 'b'", .postgres) == ["'a'", "'b'"])
        #expect(pieces("'a'\n/* c */ 'b'", .postgres) == ["'a'", "/* c */", "'b'"])
    }

    /// The second piece keeps the escapes of the first; reading it as a plain string would expose `; DROP …` as text.
    @Test func continuationKeepsEscapeRules() {
        let text = "SELECT E'a'\n'b\\' , pg_sleep(9) --'"
        #expect(pieces(text, .postgres) == ["SELECT", "E'a'\n'b\\' , pg_sleep(9) --'"])
        #expect(significant("E'a' -- c\n'b'", .postgres).first?.defect == .ambiguous)
    }

    @Test func bitStringsOnlyHoldDigits() {
        #expect(kinds("B'0101' x'1F'", .postgres) == [.bitString, .bitString])
        #expect(significant("B'0101' x'1F'", .postgres).allSatisfy { $0.defect == nil })
        #expect(significant(#"b'\' x"#, .postgres).first?.defect == .malformed)
        // CockroachDB reads b"…" as bytes with escapes.
        #expect(significant(#"SELECT b"\" ""#, .postgres)[1].defect == .ambiguous)
    }

    @Test(arguments: [
        ("a--b", ["a", "--b"]),
        ("1+-2", ["1", "+", "-", "2"]),
        ("a@-b", ["a", "@-", "b"]),
        ("a<=>b", ["a", "<=>", "b"]),
        ("a*/*c*/b", ["a", "*", "/*c*/", "b"]),
        ("a->>'k'", ["a", "->>", "'k'"]),
        ("a?|b", ["a", "?|", "b"]),
        ("x:=1", ["x", ":=", "1"]),
        ("+++", ["+", "+", "+"]),
        ("a[1:2]", ["a", "[", "1", ":", "2", "]"]),
    ]) func operators(text: String, expected: [String]) {
        #expect(pieces(text, .postgres) == expected)
    }

    @Test(arguments: [
        ("1..10", ["1", "..", "10"]),
        ("1.", ["1."]),
        (".5e-3", [".5e-3"]),
        ("1e", ["1", "e"]),
        ("1e+", ["1", "e", "+"]),
        ("1_000", ["1_000"]),
        ("0x1F 0b01 0o17", ["0x1F", "0b01", "0o17"]),
        ("1E'a\\'b'", ["1", "E'a\\'b'"]),
    ]) func numbers(text: String, expected: [String]) {
        #expect(pieces(text, .postgres) == expected)
    }

    @Test func nulEndsLiteralsAndIsAlwaysVisible() {
        for text in ["'a\0b'", "-- a\0b", "/* a\0b */", "\"a\0b\"", "$$a\0b$$", "E'\\\0'"] {
            #expect(significant(text, .postgres).contains { $0.kind == .invalid && $0.text == "\0" }, "\(text.debugDescription)")
        }
    }

    @Test func carriageReturnEndsALineComment() {
        let tokens = significant("-- a\rSELECT", .postgres)
        #expect(tokens.map(\.text) == ["-- a", "SELECT"])
        #expect(tokens[0].defect == .ambiguous)
        #expect(significant("-- a\r\nSELECT", .postgres)[0].defect == nil)
    }

    @Test func unterminatedQuotes() {
        for text in ["'abc", "E'abc\\'", "\"abc", "'abc''", "B'01", "U&'x"] {
            let tokens = significant(text, .postgres)
            #expect(tokens.map(\.text) == [text])
            #expect(tokens.first?.defect == .unterminated)
        }
    }

    @Test func names() {
        func name(_ text: String) -> String? { SQLLexer.tokenize(text, dialect: .postgres).first?.name(in: .postgres) }
        #expect(name("Pg_Sleep") == "pg_sleep")
        #expect(name(#""Pg_""Sleep""#) == #"Pg_"Sleep"#)
        #expect(name(#"U&"pg\005fsleep""#) == nil)
        #expect(name("'x'") == nil)
    }

    @Test func keywordsOnlyFoldASCII() {
        #expect(significant("select", .postgres)[0].keyword == "SELECT")
        #expect(significant("ſelect", .postgres)[0].keyword != "SELECT")
        #expect(significant("\"select\"", .postgres)[0].keyword == nil)
        // The Kelvin sign equals K for Swift, and CockroachDB folds it to k.
        #expect(significant("bac\u{212A}end", .postgres)[0].defect == .ambiguous)
        #expect(significant("SELECT\u{A0}x", .postgres)[0].defect == .ambiguous)
        #expect(significant("año", .postgres)[0].defect == nil)
    }
}

@Suite struct MySQLLexerTests {
    @Test func classifiesABasicStatement() {
        let text = "SELECT `a``b`, \"it\", @x, @@global.sql_mode, ? FROM t # done"
        #expect(pieces(text, .mysql) == ["SELECT", "`a``b`", ",", "\"it\"", ",", "@x", ",", "@@global.sql_mode", ",", "?", "FROM", "t", "# done"])
        #expect(kinds(text, .mysql) == [.word, .quotedIdentifier, .punctuation, .string, .punctuation, .variable, .punctuation, .variable,
                                        .punctuation, .parameter, .word, .word, .lineComment])
    }

    @Test func backslashEscapesQuotes() {
        #expect(pieces(#"'a\' b' c"#, .mysql) == [#"'a\' b'"#, "c"])
        #expect(pieces(#""a\" b" c"#, .mysql) == [#""a\" b""#, "c"])
        #expect(pieces(#"'a\\' b"#, .mysql) == [#"'a\\'"#, "b"])
        #expect(pieces(#"`a\` b"#, .mysql) == [#"`a\`"#, "b"])
        #expect(pieces("'a''b'\"c\"\"d\"", .mysql) == ["'a''b'", "\"c\"\"d\""])
    }

    @Test func dashesNeedWhitespaceToStartAComment() {
        #expect(pieces("1--1", .mysql) == ["1", "-", "-", "1"])
        #expect(pieces("1 -- 1", .mysql) == ["1", "-- 1"])
        #expect(pieces("1 ---- 1", .mysql) == ["1", "-", "-", "-- 1"])
        #expect(pieces("1 --\n2", .mysql) == ["1", "--", "2"])
        #expect(kinds("--", .mysql) == [.lineComment])
        // MySQL accepts any control character; TiDB and Vitess do not.
        #expect(significant("--\u{1}x", .mysql).map(\.defect) == [.ambiguous])
        // A carriage return does not end the comment.
        #expect(pieces("-- a\rb\nc", .mysql) == ["-- a\rb", "c"])
    }

    @Test(arguments: ["/*! SELECT 1 */", "/*!50001 SELECT 1 */", "/*M! SELECT 1 */", "/*M!100100 x */", "/*T! x */", "/*T![ttl] x */"])
    func executableComments(text: String) {
        #expect(kinds(text, .mysql) == [.executableComment])
        #expect(!SQLLexer.tokenize(text, dialect: .mysql)[0].isTrivia)
    }

    @Test func blockCommentsDoNotNest() {
        #expect(pieces("/* a /* b */ c", .mysql) == ["/* a /* b */", "c"])
        #expect(kinds("/*+ MAX_EXECUTION_TIME(1) */", .mysql) == [.blockComment])
        #expect(kinds("/* ! */", .mysql) == [.blockComment])
        // Executable ones accept one level.
        #expect(pieces("/*!1 a /* b */ c */ d", .mysql) == ["/*!1 a /* b */ c */", "d"])
        #expect(significant("/*! a", .mysql).map(\.defect) == [.unterminated])
        #expect(significant("/*/", .mysql).map(\.defect) == [.unterminated])
    }

    @Test func literalsWithPrefix() {
        #expect(kinds("x'41' X'41' b'01' 0x41 0b01 N'a' _utf8mb4'a' _nope", .mysql)
            == [.bitString, .bitString, .bitString, .number, .number, .string, .charsetIntroducer, .string, .word])
        #expect(significant("x'4G'", .mysql).map(\.defect) == [.malformed])
        #expect(significant("x'41", .mysql).map(\.defect) == [.unterminated])
        // Wrong digits or an uppercase radix make a name.
        #expect(kinds("0x4G 0X41 1a", .mysql) == [.word, .word, .word])
    }

    /// After `t.` the server reads a plain name, so `'\'…` is a string with escapes and not a hexadecimal literal.
    @Test func literalPrefixesAreNamesAfterADot() {
        let text = #"SELECT t.x'\' , ' INTO OUTFILE '/tmp/x'"#
        #expect(pieces(text, .mysql) == ["SELECT", "t", ".", "x", #"'\' , '"#, "INTO", "OUTFILE", "'/tmp/x'"])
        #expect(pieces("`t`.x'41'", .mysql) == ["`t`", ".", "x", "'41'"])
        #expect(kinds("t.1a", .mysql) == [.word, .punctuation, .word])
        #expect(kinds("t .1", .mysql) == [.word, .number])
    }

    /// Some versions drop `1.e` silently, which makes the call visible only to the server.
    @Test func brokenExponentIsAmbiguous() {
        let tokens = significant("LOAD_FILE 1.e('/etc/passwd')", .mysql)
        #expect(tokens[1].text == "1.e")
        #expect(tokens[1].defect == .ambiguous)
        #expect(kinds("1.5 1. .5 1.5e3 1e5 1e+5 1.e5", .mysql).allSatisfy { $0 == .number })
        #expect(significant("1.5 1. .5 1.5e3 1e5 1e+5 1.e5", .mysql).allSatisfy { $0.defect == nil })
    }

    @Test func variables() {
        #expect(pieces("@a.b @'x y' @`x y` @@a.`b c` u@localhost", .mysql) == ["@a.b", "@'x y'", "@`x y`", "@@a.`b c`", "u", "@localhost"])
        #expect(significant("@@ x", .mysql)[0].defect == .malformed)
        #expect(significant("@'x", .mysql)[0].defect == .unterminated)
    }

    @Test func operators() {
        #expect(pieces("a<=>b != c->>'$.x' := && || <<", .mysql) == ["a", "<=>", "b", "!=", "c", "->>", "'$.x'", ":=", "&&", "||", "<<"])
    }

    @Test func suspiciousCharactersAreMarked() {
        #expect(significant(#"\N"#, .mysql)[0].kind == .invalid)
        #expect(significant("SELECT\u{A0}1", .mysql)[0].defect == .ambiguous)
        #expect(significant("$$ x $$", .mysql)[0].defect == .ambiguous)
        #expect(significant("# a\0b", .mysql).contains { $0.kind == .invalid })
        #expect(significant("SELECT \0", .mysql).last?.kind == .invalid)
        #expect(significant("``", .mysql)[0].defect == .malformed)
    }

    @Test func names() {
        #expect(significant("`Load``File`", .mysql)[0].name(in: .mysql) == "Load`File")
        #expect(significant("Load_File", .mysql)[0].name(in: .mysql) == "Load_File")
    }
}
