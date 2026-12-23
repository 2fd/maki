import DBCore
import DBLanguage
import Testing

@Suite struct NewDialectEditorTests {
    /// `¦` marks the cursor.
    private func context(_ marked: String, _ dialect: SQLDialect) -> SQLContext {
        let cursor = Array(marked.utf16).firstIndex(of: 0xA6) ?? 0
        return SQLContext(text: marked.replacing("¦", with: ""), cursor: cursor, dialect: dialect)
    }
    private func tables(_ context: SQLContext) -> [String] {
        context.tables.map { [$0.catalog, $0.schema, $0.name].compactMap(\.self).joined(separator: "/") + ($0.alias.map { " \($0)" } ?? "") + ($0.isDerived ? "*" : "") }
    }

    @Test(arguments: [
        ("SELECT * FROM my-project-2.sales.orders AS o WHERE ¦", ["my-project-2/sales/orders o"]),
        ("SELECT ¦ FROM `my-project.sales.orders` o, sales.`items`, `sales.items` i", ["my-project/sales/orders o", "sales/items", "sales/items i"]),
        ("FROM orders |> WHERE ¦", ["orders"]),
        ("FROM orders |> JOIN items i USING (id) |> SELECT ¦", ["orders", "items i"]),
        ("SELECT * EXCEPT (¦) FROM sales.orders", ["sales/orders"]),
        ("SELECT ¦ FROM a-1.b.c, UNNEST(x) AS y", ["a-1/b/c", "y*"]),
        ("SELECT ¦ FROM orders QUALIFY x", ["orders"]),
    ])
    func findsTheTablesOfBigQuery(_ text: String, _ expected: [String]) { #expect(tables(context(text, .bigquery)) == expected) }

    @Test(arguments: [
        ("FROM t |> AGGREGATE ¦", .select), ("FROM t |> SET ¦", .set), ("FROM t |> DROP ¦", .select), ("FROM t |> EXTEND a AS b |> WHERE ¦", .where), ("FROM t |> ORDER BY ¦", .orderBy),
        ("FROM t |> JOIN ¦", .from), ("FROM ¦", .from), ("SELECT * EXCEPT (¦", .select), ("SELECT * FROM t QUALIFY ¦", .having), ("SELECT '''a\n¦b'''", .literal), ("SELECT 1 # ¦", .literal),
        ("WITH a AS (SELECT 1) FROM ¦", .from),
    ] as [(String, SQLContext.Clause)])
    func findsTheClauseOfBigQuery(_ text: String, _ clause: SQLContext.Clause) { #expect(context(text, .bigquery).clause == clause, "\(text)") }

    @Test(arguments: [
        ("SELECT * FROM my-project.sales.or¦", ["my-project", "sales"], "or", "or"),
        ("SELECT * FROM `my-project.sales.or¦`", ["my-project", "sales"], "or", "or"),
        ("SELECT * FROM `my-project.sales.or¦", ["my-project", "sales"], "or", "or"),
        ("SELECT * FROM `my-project.sales`.or¦", ["my-project", "sales"], "or", "or"),
        ("SELECT * FROM `or¦`", [], "or", "`or"),
        ("SELECT o.na¦ FROM orders o", ["o"], "na", "na"),
    ])
    func findsThePathBeforeTheCursor(_ text: String, _ qualifier: [String], _ prefix: String, _ replaced: String) {
        let context = context(text, .bigquery), plain = text.replacing("¦", with: "")
        #expect(context.qualifier == qualifier && context.prefix == prefix && slice(plain, context.prefixRange) == replaced, "\(context)")
    }

    @Test func findsTheTablesOfSQLite() {
        #expect(tables(context("SELECT ¦ FROM [my table] AS a, \"b\" INDEXED BY i, `c` NOT INDEXED, main.d", .sqlite)) == ["my table a", "b", "c", "main/d"])
        #expect(context("SELECT [na¦", .sqlite).prefix == "na")
        #expect(context("INSERT OR REPLACE INTO ¦", .sqlite).clause == .tableName)
        #expect(context("SELECT 1; SELECT * FROM t WHERE ¦", .sqlite).clause == .where)
    }

    private func highlighted(_ text: String, _ dialect: SQLDialect) -> [String] {
        SyntaxHighlighter.tokens(in: text, language: .sql(dialect)).filter { $0.kind != .operator }.map { "\(slice(text, $0.range)):\($0.kind)" }
    }

    @Test func colorsTheText() {
        #expect(highlighted("PRAGMA table_info([a b]); SELECT x'00', :p, count(*) GLOB 'a' -- b", .sqlite)
            == ["PRAGMA:keyword", "table_info:function", "[a b]:identifier", "SELECT:keyword", "x'00':string", ":p:parameter", "count:function", "GLOB:keyword", "'a':string", "-- b:comment"])
        #expect(highlighted("FROM `a.b` |> WHERE x = r'\\d' AND @p # c\nQUALIFY UNNEST(y)", .bigquery)
            == ["FROM:keyword", "`a.b`:identifier", "WHERE:keyword", "x:identifier", "r'\\d':string", "AND:keyword", "@p:parameter", "# c:comment", "QUALIFY:keyword", "UNNEST:keyword", "y:identifier"])
        #expect(highlighted("SELECT 'a", .sqlite).last == "'a:invalid")
    }

    @Test func largeTextsAreFast() {
        let clock = ContinuousClock()
        for (dialect, piece) in [(SQLDialect.sqlite, "SELECT [a], $b(;), 'c' FROM t; -- d\n"), (.bigquery, "SELECT a-b.c, `d.e`, '''f''' FROM my-p-1.d.t |> WHERE x;\n"), (.bigquery, "BEGIN SELECT 1; "), (.sqlite, "[["), (.bigquery, "''' ' "),
                                 (.sqlite, "/* "), (.bigquery, "a-1"), (.sqlite, "$a("), (.bigquery, "`a.b`."), (.bigquery, "a.")] {
            let text = String(repeating: piece, count: 100_000 / piece.utf16.count)
            let time = clock.measure {
                _ = StatementSplitter.split(text, language: .sql(dialect))
                _ = SyntaxHighlighter.tokens(in: text, language: .sql(dialect))
                _ = SQLContext(text: text, cursor: text.utf16.count, dialect: dialect)
            }
            #expect(time < .seconds(6), "\(piece)")
        }
    }
}
