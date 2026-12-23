import DBCore
import DBLanguage
import Testing

@Suite struct SyntaxHighlighterTests {
    private func highlight(_ text: String, _ language: QueryLanguage) -> [String] {
        SyntaxHighlighter.tokens(in: text, language: language).map { "\(slice(text, $0.range)):\($0.kind)" }
    }

    @Test func colorsSQL() {
        #expect(highlight("SELECT count(*), u.select FROM \"T\" -- x\nWHERE a = $1 AND b='c' \\", .sql(.postgres)) == [
            "SELECT:keyword", "count:function", "(:operator", "*:operator", "):operator", ",:operator", "u:identifier", ".:operator",
            "select:identifier", "FROM:keyword", "\"T\":identifier", "-- x:comment", "WHERE:keyword", "a:identifier", "=:operator", "$1:parameter",
            "AND:keyword", "b:identifier", "=:operator", "'c':string", "\\:invalid",
        ])
        #expect(highlight("SELECT @a, _utf8'x', 0x1F /*! y */ 'open", .sql(.mysql)) == [
            "SELECT:keyword", "@a:parameter", ",:operator", "_utf8:keyword", "'x':string", ",:operator", "0x1F:number", "/*! y */:comment", "'open:invalid",
        ])
        // Correct but ambiguous literals are not marked as errors.
        #expect(highlight(#"'C:\'"#, .sql(.postgres)) == [#"'C:\':string"#])
    }

    @Test func colorsConsoles() {
        #expect(highlight("set a \"b\" 10\nNOPE 'open x", .redis) == ["set:keyword", "a:identifier", "\"b\":string", "10:number", "NOPE:function", "'open x:invalid"])
        #expect(highlight("get a", .memcached) == ["get:keyword", "a:identifier"])
    }

    @Test func colorsMongo() {
        #expect(highlight("db.a.find({$gt: ObjectId('x'), r: /a b/i, t: true}) // c", .mongo) == [
            "db:identifier", ".:operator", "a:identifier", ".:operator", "find:function", "(:operator", "{:operator", "$gt:keyword", "::operator",
            "ObjectId:function", "(:operator", "'x':string", "):operator", ",:operator", "r:identifier", "::operator", "/a b/i:string", ",:operator",
            "t:identifier", "::operator", "true:keyword", "}:operator", "):operator", "// c:comment",
        ])
    }

    @Test func languageFollowsTheEngine() {
        #expect(Engine.allCases.map { QueryLanguage(engine: $0) } == [.sql(.postgres), .sql(.mysql), .sql(.sqlite), .sql(.bigquery), .redis, .memcached, .mongo])
        #expect(QueryLanguage(engine: .mysql).sqlDialect == .mysql && QueryLanguage(engine: .redis).sqlDialect == nil)
    }

    @Test func handlesLargeDocuments() {
        let line = "SELECT u.id, coalesce(u.name, 'none') AS name, $1::int FROM public.users u WHERE u.age >= 21; -- note\n"
        let text = String(repeating: line, count: 200_000 / line.utf16.count + 1)
        let mongo = String(repeating: "db.users.find({age: {$gt: 21}, name: /^a/i}).sort({_id: -1}).limit(10)\n", count: 3_000)
        let clock = ContinuousClock()
        // A generous bound for a debug build on a busy machine: it catches quadratic behaviour, not small slowdowns.
        #expect(clock.measure { _ = SyntaxHighlighter.tokens(in: text, language: .sql(.postgres)) } < .seconds(3))
        #expect(clock.measure { _ = SyntaxHighlighter.tokens(in: mongo, language: .mongo) } < .seconds(3))
        #expect(clock.measure { _ = StatementSplitter.split(text, language: .sql(.postgres)) } < .seconds(3))
    }

    @Test func vocabularyIsUsable() {
        for engine in Engine.allCases {
            let language = QueryLanguage(engine: engine)
            let words = Vocabulary.keywords(for: language)
            #expect(!words.isEmpty && Set(words).count == words.count, "\(engine)")
            let functions = Vocabulary.functions(for: language)
            #expect(Set(functions).count == functions.count, "\(engine)")
            if language.sqlDialect != nil { #expect(functions.count > 50 && words.allSatisfy { $0 == $0.uppercased() } && functions.allSatisfy { $0 == $0.lowercased() }, "\(engine)") }
        }
        #expect(Vocabulary.functions(for: .mongo).contains("ObjectId"))
        #expect(Vocabulary.functions(for: .sql(.postgres)).contains("jsonb_set"))
    }
}

@Suite struct SQLContextTests {
    /// `|` marks the cursor.
    private func context(_ marked: String, _ dialect: SQLDialect = .postgres) -> SQLContext {
        let cursor = Array(marked.utf16).firstIndex(of: 0x7C) ?? 0
        return SQLContext(text: marked.replacing("|", with: "", maxReplacements: 1), cursor: cursor, dialect: dialect)
    }
    private func tables(_ context: SQLContext) -> [String] {
        context.tables.map { ($0.schema.map { "\($0)." } ?? "") + $0.name + ($0.alias.map { " \($0)" } ?? "") + ($0.isDerived ? "*" : "") }
    }

    @Test(arguments: [
        ("|", .statement), ("SEL|", .statement), ("SELECT |", .select), ("SELECT a, f(|) FROM t", .select), ("SELECT * FROM |", .from),
        ("SELECT * FROM t JOIN |", .from), ("SELECT * FROM t JOIN u ON |", .on), ("SELECT * FROM t WHERE |", .where), ("SELECT * FROM t WHERE (a = |", .where),
        ("SELECT * FROM t GROUP BY |", .groupBy), ("SELECT * FROM t GROUP BY a HAVING |", .having), ("SELECT * FROM t ORDER BY |", .orderBy),
        ("SELECT * FROM t LIMIT |", .limit), ("INSERT INTO |", .tableName), ("INSERT INTO t (|", .insertColumns), ("INSERT INTO t (a) VALUES (|", .values),
        ("UPDATE |", .tableName), ("UPDATE t SET |", .set), ("UPDATE t SET a = 1 WHERE |", .where), ("DELETE FROM |", .from), ("DROP TABLE |", .tableName),
        ("DELETE FROM t RETURNING |", .returning), ("SELECT 'a|b'", .literal), ("SELECT 1 -- a|", .literal), ("SELECT 1; |", .statement),
        ("SELECT 1; SELECT * FROM |", .from), ("SELECT extract(year FROM |", .select), ("SELECT a FROM t UNION |", .statement),
        ("INSERT INTO t (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET |", .set), ("GRANT |", .other),
    ] as [(String, SQLContext.Clause)]) func findsTheClause(text: String, clause: SQLContext.Clause) {
        #expect(context(text).clause == clause, "\(text)")
    }

    @Test func findsTablesAndAliases() {
        #expect(tables(context("SELECT | FROM public.users AS u, \"Orders\" o LEFT JOIN items ON u.id = items.id WHERE x")) == ["public.users u", "Orders o", "items"])
        #expect(tables(context("UPDATE users u SET | WHERE 1")) == ["users u"])
        #expect(tables(context("INSERT INTO `My Table` (|", .mysql)) == ["My Table"])
        #expect(tables(context("SELECT | FROM t1 STRAIGHT_JOIN t2 USING (id)", .mysql)) == ["t1", "t2"])
        #expect(tables(context("SELECT | FROM (SELECT 1 FROM a) s, generate_series(1, 2) g")) == ["s*", "g*"])
        #expect(tables(context("SELECT 1 FROM a; SELECT | FROM b")) == ["b"])
        #expect(tables(context("SELECT a FROM t UNION SELECT | FROM u")) == ["u"])
        // The name being written is not a table yet.
        #expect(tables(context("SELECT * FROM users JOIN ord|")) == ["users"])
    }

    @Test func innerQueriesSeeOuterTables() {
        let inner = context("WITH recent AS (SELECT 1), old (x) AS (SELECT 2) SELECT * FROM users u WHERE EXISTS (SELECT | FROM orders o)")
        #expect(tables(inner) == ["orders o", "users u"])
        #expect(inner.commonTableExpressions == ["recent", "old"])
        #expect(inner.clause == .select)
        #expect(tables(context("SELECT | FROM users u WHERE EXISTS (SELECT 1 FROM orders)")) == ["users u"])
    }

    @Test func splitsQualifierAndPrefix() {
        let member = context("SELECT u.na| FROM users u")
        #expect(member.qualifier == ["u"] && member.prefix == "na" && member.prefixRange == 9..<11)
        #expect(tables(member) == ["users u"])
        let empty = context("SELECT 1; SELECT \"Public\".Users.| FROM users")
        #expect(empty.qualifier == ["Public", "users"] && empty.prefix.isEmpty && empty.prefixRange == 32..<32)
        #expect(tables(empty) == ["users"])
        let quoted = context("SELECT * FROM \"Us|")
        #expect(quoted.prefix == "Us" && quoted.prefixRange == 14..<17 && quoted.clause == .from)
        #expect(context("SELECT a |").qualifier.isEmpty)
    }

    @Test func clampsTheCursor() {
        #expect(SQLContext(text: "SELECT ", cursor: 99, dialect: .postgres).clause == .select)
        #expect(SQLContext(text: "SELECT ", cursor: -5, dialect: .postgres).clause == .statement)
    }
}
