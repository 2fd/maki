@testable import DBBigQuery
import Testing

@Suite("BigQuery: names in a text", .timeLimit(.minutes(1))) struct CodeReadingTests {
    @Test(arguments: [
        ("SELECT * FROM orders", ["orders"]), ("SELECT a, b FROM s.a, s.b AS x, (SELECT 1 FROM s.c), s.d WHERE f IN (1, 2)", ["s.a", "s.b", "s.c", "s.d"]),
        ("SELECT * FROM my-project-2.sales.orders", ["my-project-2.sales.orders"]), ("SELECT * FROM `my-project.sales`.orders JOIN `p.s.t` USING (id, day)", ["my-project.sales.orders", "p.s.t"]),
        ("FROM s.a |> JOIN s.b ON a.x = b.x |> WHERE a.y > 1, b |> UNION ALL (FROM s.c)", ["s.a", "s.b", "s.c"]), ("SELECT * FROM s.f(TABLE s.a, 1), s.b", ["s.a", "s.b"]),
        ("SELECT EXTRACT(YEAR FROM t.day), a IS DISTINCT FROM t.b FROM s.a AS t", ["s.a"]), ("MERGE s.a USING s.b ON TRUE WHEN MATCHED THEN DELETE", ["s.a", "s.b"]),
        ("INSERT s.e (x) SELECT 1 FROM s.f(2)", ["s.e"]), ("INSERT INTO s.a (x, y) SELECT x, y FROM (s.b CROSS JOIN s.c), UNNEST(z) AS q, s.d", ["s.a", "s.b", "s.c", "s.d"]), ("UPDATE s.a SET x = 1, y = 2 FROM s.b WHERE TRUE", ["s.a", "s.b"]),
        ("WITH a AS (SELECT * FROM s.x) SELECT * FROM a ORDER BY b, c", ["a", "s.x"]), ("SELECT 'FROM s.x' -- FROM s.y\nFROM s.z", ["s.z"]),
        ("SELECT * FROM `p.region-us.INFORMATION_SCHEMA.JOBS`, `p.s`.INFORMATION_SCHEMA.TABLES, `a.com:p`.`region-eu`.information_schema.JOBS", []),
    ])
    func tables(_ text: String, _ expected: [String]) { #expect(Set(CodeReading(text).tables.map { $0.joined(separator: ".") }) == Set(expected)) }

    /// The projects of a domain have dots in their name.
    @Test(arguments: ["`example.com:old.sales.v`", "`example.com:old`.sales.v", "`example.com:old.sales`.v", "`example.com:old`.`sales`.`v`"])
    func domains(_ name: String) {
        #expect(CodeReading("SELECT * FROM \(name) AS v, v.items").tables == [["example.com:old", "sales", "v"], ["v", "items"]])
        for call in [name, "SAFE.\(name)"] { #expect(CodeReading("SELECT \(call)(1)").routines == [["example.com:old", "sales", "v"]]) }
    }

    @Test(arguments: [
        "SELECT * FROM `p.c.n.t`", "SELECT * FROM p.c.n.t", "SELECT * FROM `example.com:old`.v", "SELECT * FROM `example.com:old.a.b.v`", "SELECT * FROM `example.com:old`", "SELECT * FROM `a.com:b.c:d.v`",
        "SELECT * FROM t AS o, o.a.b.c", "SELECT * FROM `p.INFORMATION_SCHEMA.n.t`", "SELECT p.c.n.f(1)", "SELECT `example.com:old.f`(1)", "SELECT SAFE.p.c.n.f(1)", "SELECT `a:b`(1)",
    ])
    func strangeNames(_ text: String) { #expect(CodeReading(text).strangeNames.count == 1) }

    @Test(arguments: [
        ("SELECT s.f(x), p.s.g(y), NET.HOST(z), COUNT(*), IF(a, b, c)", ["s.f", "p.s.g"]), ("SELECT `p.s.f`(1), a-s.f(2)", ["p.s.f", "a-s.f", "s.f"]),
        ("SELECT (x).(s.f)(1), SAFE.s.g(1)", ["s.f", "s.g"]), ("SELECT x IN (1), (2)", []), ("WITH q AS (SELECT a FROM s.t) (SELECT 1)", []), ("SELECT mine(1)", ["mine"]), ("INSERT INTO s.a (x) VALUES (s.f(1))", ["s.f"]), ("SELECT 's.f(1)'", []),
        // A dataset can have the name of a namespace.
        ("SELECT net.mine(1), NET.IP_TRUNC(a, 1), hll_count.`mine`(1), HLL_COUNT.MERGE(a), KLL_QUANTILES.MERGE_PARTIAL(a), AEAD.ENCRYPT(a, b, c)", ["net.mine", "hll_count.mine"]),
    ])
    func functions(_ text: String, _ expected: [String]) { #expect(Set(CodeReading(text).routines.map { $0.joined(separator: ".") }) == Set(expected)) }

    @Test(arguments: [
        ("SELECT AI.GENERATE('x')", 1), ("SELECT `AI.GENERATE`('x')", 1), ("SELECT `\\x41I`.generate('x')", 1), ("SELECT ai . /* x */ generate ('x')", 1), ("SELECT 1-AI.SCORE('x')", 1), ("SELECT a-AI.SCORE('x')", 1),
        ("SELECT AI.GENERATE('x'), AI.GENERATE('y'), ML.TRANSLATE(MODEL m, TABLE t)", 2), ("SELECT ai.name FROM s.t AS ai", 0), ("SELECT ML.TF_IDF(a, 1, 1)", 0), ("SELECT external_query('a', 'b')", 1),
        ("SELECT OBJ.MAKE_REF('a', 'b')", 0), ("CALL BQ.JOBS.CANCEL('x')", 1), ("SELECT 'AI.GENERATE(1)'", 0),
        ("SELECT * FROM GRAPH_TABLE(g MATCH (n))", 1), ("SELECT * FROM EXTERNAL_OBJECT_TRANSFORM(TABLE t, ['SIGNED_URL'])", 1),
        ("SELECT * FROM VECTOR_SEARCH(TABLE s.t, 'v', query_value => [0.1, -2])", 0), ("SELECT * FROM VECTOR_SEARCH(TABLE s.t, 'v', query_value => 'any text')", 1), ("SELECT * FROM `vector_search`(TABLE s.t, 'v', TABLE s.u)", 1),
        ("SELECT * FROM s.t |> CALL VECTOR_SEARCH('v', TABLE s.u)", 1), ("SELECT (TABLE s.t).(VECTOR_SEARCH)('v', query_value => [0.1])", 1), ("SELECT * FROM SAFE.VECTOR_SEARCH(TABLE s.t, 'v', query_value => a.b)", 1),
        ("SELECT * FROM example.com:old.sales.v", 1), ("again: LOOP SELECT 1; END LOOP again;", 0), ("SELECT 'a:b', `a.com:b.c.d`.x", 0),
    ])
    func effects(_ text: String, _ count: Int) { #expect(CodeReading(text).effects.count == count) }

    /// All that Google has in `KEYS` and what it asks of Cloud KMS: https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/aead_encryption_functions
    @Test func keys() {
        for name in ["ADD_KEY_FROM_RAW_BYTES", "KEYSET_FROM_JSON", "KEYSET_LENGTH", "KEYSET_TO_JSON", "NEW_KEYSET", "ROTATE_KEYSET"] { #expect(CodeReading("SELECT KEYS.\(name)(a)").effects.isEmpty) }
        for call in ["KEYS.KEYSET_CHAIN", "KEYS.NEW_WRAPPED_KEYSET", "KEYS.REWRAP_KEYSET", "KEYS.ROTATE_WRAPPED_KEYSET", "`keys`.rotate_wrapped_keyset", "SAFE.KEYS.ROTATE_WRAPPED_KEYSET", "KEYS.SOMETHING_NEW", "DLP_KEY_CHAIN", "SAFE.DLP_KEY_CHAIN"] {
            #expect(CodeReading("SELECT DLP_DETERMINISTIC_ENCRYPT(\(call)('gcp-kms://x', w), a, '')").effects.first?.contains("service of keys of Google") == true, "\(call)")
        }
        #expect(CodeReading("SELECT ST_REGIONSTATS(g, 'ee://x')").effects.first?.contains("Earth Engine") == true)
    }

    @Test func marks() {
        #expect(CodeReading("SELECT 1; SELECT 2").isScript && !CodeReading("SELECT ';' ; ; -- a").isScript)
        #expect(CodeReading("# legacySQL\nSELECT 1").isLegacySQL && !CodeReading("SELECT '#legacySQL'").isLegacySQL)
        #expect(CodeReading("SELECT 'a").isAmbiguous && !CodeReading("SELECT 'a'").isAmbiguous)
        for text in ["", ".", ")))", "((((", "a.", "FROM", "FROM a-", "FROM `", ",,,", "a-b-.c(", "FROM .a.b"] { _ = CodeReading(text) }
        // Nobody waits for a text that is made to keep the app busy.
        #expect(CodeReading("SELECT " + String(repeating: "a-", count: 100_000) + "a.b(1)").routines.count == 2)
        #expect(CodeReading("SELECT * FROM " + String(repeating: "(", count: 100_000)).tables.isEmpty)
    }
}
