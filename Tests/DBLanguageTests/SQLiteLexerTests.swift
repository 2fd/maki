import DBCore
import DBLanguage
import Testing

@Suite struct SQLiteLexerTests {
    @Test func readsEveryFormOfNameAndLiteral() {
        let text = #"SELECT "a""b", [c "d], `e``f`, 'it''s', x'0aFF', 1_000, 0x1F, .5e-3, 1.e5, "" FROM t"#
        #expect(pieces(text, .sqlite) == ["SELECT", #""a""b""#, ",", #"[c "d]"#, ",", "`e``f`", ",", "'it''s'", ",", "x'0aFF'", ",", "1_000", ",", "0x1F", ",", ".5e-3", ",", "1.e5", ",", #""""#, "FROM", "t"])
        let tokens = significant(text, .sqlite)
        #expect(tokens.allSatisfy { $0.defect == nil })
        #expect(tokens.filter { $0.kind == .quotedIdentifier }.map { $0.name(in: .sqlite) } == ["a\"b", "c \"d", "e`f", ""])
        #expect(tokens.filter { $0.kind == .string || $0.kind == .bitString }.map(\.text) == ["'it''s'", "x'0aFF'"])
    }

    @Test func readsParametersAndOperators() {
        #expect(pieces("?1 ?:a@b#c$d$e a->b->>c<<d>>e<>f!=g==h||i|j&~k%l<=m>=n", .sqlite)
            == ["?1", "?", ":a", "@b", "#c$d$e", "a", "->", "b", "->>", "c", "<<", "d", ">>", "e", "<>", "f", "!=", "g", "==", "h", "||", "i", "|", "j", "&", "~", "k", "%", "l", "<=", "m", ">=", "n"])
        #expect(kinds("?1 :a @b #c $d", .sqlite) == Array(repeating: .parameter, count: 5))
        // A dollar inside of a word is part of it.
        #expect(pieces("a$b+c", .sqlite) == ["a$b", "+", "c"])
    }

    /// Without this, a semicolon or a quote could hide in the name of a parameter.
    @Test func parametersOfTclTakeWhatIsBetweenTheirBrackets() {
        for text in ["$a(b;c)", ":a(')", "@a::b(\")", "$a::b"] {
            let tokens = significant("SELECT \(text), 1", .sqlite)
            #expect(tokens.map(\.text) == ["SELECT", text, ",", "1"] && tokens[1].defect == .ambiguous, "\(text)")
        }
        #expect(significant("SELECT $a(b c)", .sqlite)[1].defect == .malformed)
    }

    @Test func aBackslashIsNoEscape() {
        #expect(pieces(#"SELECT 'a\'; DROP"#, .sqlite) == ["SELECT", #"'a\'"#, ";", "DROP"])
    }

    @Test func onlyALineFeedEndsALineComment() {
        #expect(pieces("SELECT 1 -- a\rDROP\n+ 1", .sqlite) == ["SELECT", "1", "-- a\rDROP", "+", "1"])
        #expect(kinds("1 - -1 --", .sqlite) == [.number, .operator, .operator, .number, .lineComment])
        #expect(pieces("# a", .sqlite) == ["#", "a"])
    }

    @Test(arguments: [
        ("'a", .string, .unterminated), ("\"a", .quotedIdentifier, .unterminated), ("[a", .quotedIdentifier, .unterminated), ("`a", .quotedIdentifier, .unterminated),
        ("/* a", .blockComment, .unterminated), ("'a\0b'", .string, .unterminated), ("x'0'", .bitString, .malformed), ("x'0g'", .bitString, .malformed), ("x'00", .bitString, .unterminated),
        ("1a", .number, .malformed), ("1.load_extension", .number, .malformed), ("0x1g", .number, .malformed), ("!", .invalid, .malformed), ("{", .invalid, .malformed), ("^", .invalid, .malformed),
        ("\\", .invalid, .malformed), ("]", .invalid, .malformed), (":", .invalid, .malformed), ("\0", .invalid, .malformed), ("\u{FEFF}", .whitespace, .ambiguous),
    ] as [(String, SQLToken.Kind, SQLToken.Defect)])
    func marksWhatCannotBeTrusted(_ text: String, _ kind: SQLToken.Kind, _ defect: SQLToken.Defect) {
        let token = SQLLexer.tokenize(text, dialect: .sqlite).first
        #expect(token?.kind == kind && token?.defect == defect, "\(String(describing: token))")
    }

    // MARK: Against SQLite

    private static let hostile = ["'", "\"", "`", "[", "]", ";", "--", "/*", "*/", "\n", "\r", "\\", "$a(", ")", "é", "ñ;", "::", "\t", " ", "a", "E'", "x'", "$$", "0", "end;"]

    private func random(_ random: inout SplitMix, _ count: Int) -> String { (0..<Int.random(in: 0...count, using: &random)).map { _ in Self.hostile.randomElement(using: &random) ?? "" }.joined() }

    private func quoted(_ text: String, _ mark: String) -> String {
        mark == "[" ? "[\(text.filter { $0 != "]" })]" : mark + text.replacing(mark, with: mark + mark) + mark
    }

    @Test func readsTheSameTextAsSQLite() throws {
        let database = RealSQLite()
        var generator = SplitMix(state: 11)
        for _ in 0..<4_000 {
            let value = quoted(random(&generator, 8), "'"), name = quoted(random(&generator, 8), ["\"", "`", "["].randomElement(using: &generator) ?? "\"")
            let text = "SELECT \(value) AS \(name)"
            let tokens = significant(text, .sqlite), reading = try #require(database.read(text), "\(text)")
            #expect(tokens.count == 4 && tokens.allSatisfy { $0.defect == nil }, "\(text)")
            #expect(tokens.last?.name(in: .sqlite) == reading.columns.first, "\(text)")
            #expect(try PlainSQLiteStatement.value(of: value) == String(decoding: reading.values.first??[...] ?? [], as: UTF8.self), "\(text)")
        }
    }

    /// Pieces that are mostly right, in any order and with anything between them.
    @Test func findsTheSameEndOfAStatementAsSQLite() {
        let database = RealSQLite("CREATE TABLE t (a, b); CREATE TABLE \"x;y\" (a);")
        let trivia = [" ", "\n", "/**/", "/* ; */", "/* ' */ ", " -- ; '\n", "\t", " /* -- */ ", " -- \"\r;\n"]
        let items = ["1", ".5", "1.", "1e5", "0xFF", "'a;b'", "''';'", "x'00'", "[a;'b]", "\"a\"\"b\"", "`a;`", "$a(;)", ":a", "?1", "a->'$.x'", "t.a", "t . b", "- - 1", "-1", "1||'x'", "(1)", "~1", "NULL",
                     "'\n'", "\"--\"", "'/*'", "'*/'", "a==b", "a<>b", "1_0", "é", "2a", "'", "\"", "[", "!", "x'0'", "/*", "$a(", "{"]
        var generator = SplitMix(state: 5), accepted = 0, refused = 0
        for _ in 0..<20_000 {
            var text = "SELECT"
            for index in 0..<Int.random(in: 1...4, using: &generator) {
                text += (index > 0 ? "," : " ") + (trivia.randomElement(using: &generator) ?? "") + (items.randomElement(using: &generator) ?? "") + (trivia.randomElement(using: &generator) ?? "")
            }
            text += "FROM t" + (trivia.randomElement(using: &generator) ?? "") + ["", ";", "; SELECT 2", ";;", ";'"].randomElement(using: &generator)!
            let statement = StatementSplitter.split(text, language: .sql(.sqlite)).first
            let tokens = significant(statement?.text ?? "", .sqlite)
            guard let reading = database.read(text) else {
                refused += 1
                continue
            }
            accepted += 1
            #expect(!tokens.contains { $0.defect == .malformed || ($0.defect == .unterminated && $0.kind != .blockComment) }, "\(text)")
            // The end of SQLite has the semicolon, and what is before it that is not code.
            let end = statement.map { text.utf16.prefix($0.range.upperBound) }.flatMap { String($0) } ?? ""
            let rest = String(decoding: Array(text.utf8)[..<reading.end], as: UTF8.self).dropFirst(end.count)
            #expect(rest.allSatisfy { $0 == ";" || $0.isWhitespace }, "\(text)")
        }
        #expect(accepted > 2_000 && refused > 2_000)
    }

    /// Everything that this lexer calls malformed is an error of SQLite.
    @Test func whatIsMalformedIsAnErrorOfSQLite() {
        let database = RealSQLite("CREATE TABLE t (a, b)")
        for text in ["1a", "1.a", "0x1g", "1e5x", "x'0'", "x'0g'", "!", "{", "}", "^", "\\", "]", ":", "$a(b c)", "1__a", "@", "a::", "'a", "\"a", "[a"] {
            #expect(database.read("SELECT \(text) FROM t") == nil && significant("SELECT \(text) FROM t", .sqlite).contains { $0.defect == .malformed || $0.defect == .unterminated }, "\(text)")
        }
    }
}

extension PlainSQLiteStatement {
    /// The text of a string literal.
    static func value(of literal: String) throws -> String {
        // Only the strings that could confuse a server are parameters.
        let statement = try PlainSQLiteStatement("SELECT \(literal.dropLast());'")
        return String(statement.parameters[0].dropLast())
    }
}

@Suite struct SQLiteSplitterTests {
    private func split(_ text: String) -> [String] { StatementSplitter.split(text, language: .sql(.sqlite)).map(\.text) }

    private static let trigger = """
        CREATE TEMP TRIGGER IF NOT EXISTS "log" AFTER UPDATE OF a ON t FOR EACH ROW WHEN CASE WHEN new.a THEN 1 END BEGIN
          INSERT INTO log VALUES (CASE new.a WHEN 1 THEN 'end;' ELSE 'b' END); -- END;
          SELECT RAISE(ABORT, 'no; way') WHERE new.a = 5;
          DELETE FROM "end" WHERE a = old.a;
        END
        """

    @Test func keepsTheBodyOfATriggerWhole() {
        for head in ["", "EXPLAIN ", "EXPLAIN QUERY PLAN "] {
            #expect(split("SELECT 1; \(head)\(Self.trigger); SELECT 2") == ["SELECT 1", "\(head)\(Self.trigger)", "SELECT 2"])
        }
        #expect(split("CREATE TRIGGER begin AFTER INSERT ON begin BEGIN SELECT 1; END; SELECT 2").count == 2)
        #expect(split("create trigger a after insert on t begin select 1; select 2; end;select 3").count == 2)
    }

    @Test func aTriggerEndsWhereSQLiteSaysSo() throws {
        let database = RealSQLite("CREATE TABLE t (a); CREATE TABLE log (a); CREATE TABLE \"end\" (a);")
        for trigger in [Self.trigger, "CREATE TRIGGER begin AFTER INSERT ON t BEGIN SELECT 1; END", "CREATE TRIGGER [a;b] AFTER DELETE ON t BEGIN SELECT CASE 1 WHEN 1 THEN 2 END; SELECT 1 AS \"end\"; END"] {
            let text = "\(trigger); SELECT 1", reading = try #require(database.read(text), "\(trigger)")
            #expect(reading.end == trigger.utf8.count + 1 && split(text).first == trigger)
        }
    }

    @Test func aBlockOutsideOfATriggerIsNotOne() {
        #expect(split("BEGIN; INSERT INTO t VALUES (1); END; SELECT 1").count == 4)
        #expect(split("CREATE TABLE trigger_log (begin, end); SELECT 1").count == 2)
        #expect(split("CREATE VIEW v AS SELECT 1 AS begin; SELECT 1").count == 2)
        #expect(split("SELECT [a;b], \"c;d\", $e(;); SELECT 2").count == 2)
    }
}

@Suite struct PlainSQLiteStatementTests {
    @Test func leavesOutWhatIsNotCode() throws {
        #expect(try PlainSQLiteStatement(" -- a\n SELECT a+b /* ; */ ,\r\n  'x' -- c\nFROM t ; \n").text == "SELECT a+b , 'x' FROM t")
        #expect(try PlainSQLiteStatement("SELECT/**/1").text == "SELECT 1")
        #expect(try PlainSQLiteStatement("SELECT count(*), a->>'$.b' FROM [t]").parameters.isEmpty)
    }

    @Test func stringsThatCouldConfuseASplitterAreParameters() throws {
        let statement = try PlainSQLiteStatement("SELECT group_concat(a, '; ') FROM t WHERE b LIKE '%--%' OR c = 'it''s /*' AND d = 'plain'")
        #expect(statement.text == "SELECT group_concat(a, ?1) FROM t WHERE b LIKE ?2 OR c = ?3 AND d = 'plain'")
        #expect(statement.parameters == ["; ", "%--%", "it's /*"])
        // For Swift, a dash with an accent is not a dash.
        #expect(try PlainSQLiteStatement("SELECT '--\u{301} a'").parameters == ["--\u{301} a"])
    }

    @Test(arguments: [
        "SELECT 1; SELECT 2", "SELECT 1 AS 'a;b'", "SELECT 1 'a;b'", "SELECT * FROM 'a;b'", "SELECT * FROM 'a--b'(1)", "SELECT \"a;b\" FROM t", "SELECT [a--b] FROM t", "PRAGMA table_info('a;b')",
        "SELECT a, 'x;' FROM t WHERE b = ?", "SELECT 'a", "SELECT 1 /* a", "SELECT $a(;)", "", " ; -- a", "SELECT \u{FEFF}1", "SELECT t.'a;b' FROM t", "SELECT 'a;b'.c FROM t", "SELECT x IN 'a;b'",
        "CREATE TRIGGER a AFTER INSERT ON t BEGIN SELECT 1; END",
    ])
    func refusesWhatHasNoPlainText(_ text: String) {
        #expect { try PlainSQLiteStatement(text) } throws: { if case DBError.unsupported = $0 { true } else { false } }
    }

    /// What any splitter, right or wrong, could find.
    @Test func neverHasTheMarksOfAnotherStatement() {
        let pieces = ["'", "\"", ";", "--", "/*", "*/", "a", "[", "]", " ", "\n", "SELECT", "'a;b'", ",", "(", ")", "`", "x'00'", "$a(;)", "DROP TABLE t"]
        var generator = SplitMix(state: 3), count = 0
        for _ in 0..<20_000 {
            let text = "SELECT " + (0..<Int.random(in: 1...8, using: &generator)).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
            guard let statement = try? PlainSQLiteStatement(text) else { continue }
            count += 1
            // `*/` alone closes nothing.
            #expect(![";", "--", "/*"].contains { statement.text.contains($0) }, "\(text)")
        }
        #expect(count > 500)
    }

    @Test func givesTheSameRowsAsTheOriginal() throws {
        let database = RealSQLite("CREATE TABLE t (a, b); INSERT INTO t VALUES (1, 'x')")
        for text in ["SELECT a+b/*c*/-1, b||'y' FROM t -- z", "SELECT\na\n,\nb\nFROM\nt", "WITH q(n) AS (VALUES(1)) SELECT n FROM q"] {
            #expect(try database.read(PlainSQLiteStatement(text).text)?.values == database.read(text)?.values)
        }
    }
}
