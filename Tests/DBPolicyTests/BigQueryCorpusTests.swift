import DBCore
import DBLanguage
import DBPolicy
import Foundation
import Testing

/// There is no BigQuery to ask here: the forms come from the reference of GoogleSQL. The driver also asks BigQuery what each statement is (BQ-4).
@Suite struct BigQueryCorpusTests {
    static let reads = [
        "SELECT 1", "select * from sales.orders;", "SELECT * FROM `my-project.sales.orders`", "SELECT * FROM my-project-2.sales.orders AS o", "SELECT * FROM `my-project`.sales.`orders`", "SELECT * FROM `sales.events_*` WHERE _TABLE_SUFFIX BETWEEN '20260101' AND '20260131'",
        "SELECT 'DELETE FROM t; DROP TABLE t', \"it's\", '''a 'b' ''', \"\"\"c \"d\" \"\"\", r'\\d+', b'\\x00', rb\"\\\"\" FROM t", "SELECT 1 # DROP TABLE t", "SELECT 1 -- DROP TABLE t\n;", "/* EXTERNAL_QUERY('a', 'b') */ SELECT 1", "#standardSQL\nSELECT 1", "# a comment\n-- and another\nSELECT 1",
        "SELECT * EXCEPT (secret), t.* REPLACE (a + 1 AS a) FROM sales.t", "SELECT DISTINCT a, b AS `delete` FROM t LIMIT 10 OFFSET 5", "SELECT AS STRUCT 1 AS a, 2 AS b", "SELECT AS VALUE STRUCT(1 AS a)", "SELECT [1, 2, 3], ARRAY<INT64>[1], ARRAY[STRUCT(1, 'a')], [STRUCT<a INT64, b STRING>(1, 'x')], [[1][0]][OFFSET(0)]",
        "SELECT arr[OFFSET(0)], arr[SAFE_ORDINAL(1)], js.a.b[0].c, js['a'] FROM t", "SELECT ARRAY(SELECT x FROM UNNEST(arr) AS x WITH OFFSET AS pos ORDER BY pos), ARRAY_AGG(a IGNORE NULLS ORDER BY b LIMIT 5) FROM t", "SELECT * FROM t, UNNEST(t.items) AS item WITH OFFSET", "SELECT x FROM UNNEST(GENERATE_ARRAY(1, 10)) AS x WHERE x IN UNNEST([1, 2])",
        "SELECT * FROM a JOIN b USING (id) LEFT JOIN c ON b.id = c.id CROSS JOIN UNNEST([1])", "SELECT * FROM (SELECT 1 AS a) WHERE a IN (SELECT 2) OR EXISTS (SELECT 1)", "(SELECT 1) UNION ALL (SELECT 2)", "SELECT 1 UNION DISTINCT SELECT 2 EXCEPT DISTINCT SELECT 3 INTERSECT DISTINCT SELECT 4",
        "SELECT a, COUNT(*), COUNTIF(b > 1), SUM(c), AVG(DISTINCT d), ANY_VALUE(e HAVING MAX f), APPROX_COUNT_DISTINCT(g), STRING_AGG(h, '; ') FROM t GROUP BY a HAVING COUNT(*) > 1 ORDER BY 2 DESC NULLS LAST", "SELECT a, SUM(b) FROM t GROUP BY ROLLUP (a)", "SELECT a, b, GROUPING(a) FROM t GROUP BY GROUPING SETS ((a, b), CUBE (a), ())", "SELECT a FROM t GROUP BY ALL",
        "SELECT ROW_NUMBER() OVER (PARTITION BY a ORDER BY b), LAG(c) OVER w FROM t WINDOW w AS (PARTITION BY a ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)", "SELECT * FROM t QUALIFY RANK() OVER (PARTITION BY a ORDER BY b DESC) = 1", "SELECT * FROM t TABLESAMPLE SYSTEM (10 PERCENT)",
        "SELECT * FROM t FOR SYSTEM_TIME AS OF TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 1 HOUR)", "SELECT * FROM t PIVOT (SUM(a) FOR b IN ('x', 'y'))", "SELECT * FROM t UNPIVOT (a FOR b IN (c, d))", "SELECT CAST(a AS NUMERIC), CAST(b AS STRING FORMAT 'YYYY'), SAFE_CAST(c AS INT64), CAST(d AS NUMERIC(10, 2)) FROM t",
        "SELECT DATE '2026-01-01', TIMESTAMP '2026-01-01 00:00:00+00', DATETIME '2026-01-01', TIME '10:00:00', NUMERIC '1.5', BIGNUMERIC '1', JSON '{\"a\": 1}', INTERVAL 1 DAY, INTERVAL '1-2' YEAR TO MONTH, RANGE<DATE> '[2026-01-01, 2026-02-01)'",
        "SELECT DATE_TRUNC(d, MONTH), DATE_DIFF(a, b, DAY), DATE_ADD(d, INTERVAL 1 WEEK), EXTRACT(YEAR FROM d), FORMAT_DATE('%Y', d), PARSE_DATE('%Y', s), TIMESTAMP_TRUNC(ts, HOUR, 'UTC'), CURRENT_DATE('America/Montevideo') FROM t",
        "SELECT IF(a, 1, 2), IFNULL(b, 0), COALESCE(b, c), NULLIF(b, 0), CASE a WHEN 1 THEN 'x' ELSE 'y' END FROM t", "SELECT REGEXP_EXTRACT(a, r'(\\w+)@'), REGEXP_CONTAINS(a, r\"^a\"), SPLIT(a, ',')[SAFE_OFFSET(0)], REPLACE(a, 'x', 'y'), LEFT(a, 1), CONCAT(a, 'b') FROM t",
        "SELECT JSON_VALUE(j, '$.a'), JSON_QUERY(j, '$.b'), TO_JSON_STRING(t), PARSE_JSON('{}'), INT64(j.a), LAX_STRING(j.b) FROM t", "SELECT SAFE.SUBSTR(a, 0, -1), SAFE_DIVIDE(a, b), SAFE.PARSE_JSON(c) FROM t", "SELECT NET.HOST(url), NET.REG_DOMAIN(url), `NET`.`HOST`(url) FROM t", "SELECT HLL_COUNT.MERGE(sketch), HLL_COUNT.INIT(a) FROM t",
        "SELECT ('one two').UPPER().SUBSTR(1, 3), (url).(NET.HOST)() FROM t", "SELECT ST_DISTANCE(ST_GEOGPOINT(1, 2), g), ST_ASGEOJSON(g) FROM t", "SELECT FARM_FINGERPRINT(a), TO_HEX(SHA256(a)), GENERATE_UUID(), RAND(), SESSION_USER() FROM t", "SELECT AEAD.DECRYPT_STRING(KEYS.KEYSET_FROM_JSON(@keyset), a, b) FROM t",
        "SELECT ML.DISTANCE(a, b, 'COSINE'), ML.STANDARD_SCALER(c) OVER (), ML.NGRAMS(d, [1, 2]) FROM t", "SELECT * FROM ML.TRAINING_INFO(MODEL sales.model)", "SELECT * FROM VECTOR_SEARCH(TABLE sales.docs, 'embedding', query_value => [0.1, -2, 3e-1], top_k => 5)", "SELECT base.id FROM VECTOR_SEARCH((SELECT * FROM sales.docs WHERE a = 1), 'v', query_value => ARRAY<FLOAT64>[1], options => '{}')", "SELECT * FROM APPENDS(TABLE sales.t, NULL, NULL)", "SELECT * FROM t WHERE SEARCH(t, 'foo')",
        "SELECT WITH(a AS '123', b AS CONCAT(a, 'x'), LENGTH(b))", "SELECT (WITH(a AS 1, a + 1))", "SELECT WITH DIFFERENTIAL_PRIVACY OPTIONS(epsilon=1.0) COUNT(*) FROM t", "SELECT ARRAY_TRANSFORM(a, x -> x + 1) FROM t", "SELECT a LIKE ANY ('x%', 'y%'), a LIKE ALL UNNEST(['x']), a IS DISTINCT FROM b, a BETWEEN 1 AND 2, NOT a, -a, ~b, a << 1 FROM t",
        "WITH a AS (SELECT 1 AS x), b AS (SELECT * FROM a) SELECT * FROM b", "WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n WHERE i < 5) SELECT * FROM n", "WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n) WITH DEPTH AS d BETWEEN 1 AND 5, m AS (SELECT 1) SELECT * FROM n", "WITH RECURSIVE n AS (SELECT 1) WITH DEPTH MAX 3 SELECT * FROM n", "WITH a AS (FROM t |> SELECT x) FROM a",
        "SELECT @name, @`other name`, ?, @@session.time_zone, @@project_id", "SELECT * FROM sales.INFORMATION_SCHEMA.TABLES", "SELECT * FROM `region-us`.INFORMATION_SCHEMA.JOBS_BY_PROJECT WHERE creation_time > TIMESTAMP '2026-01-01'", "SELECT t.set, t.insert, t.export, t.call, `into`, `from` FROM t", "SELECT 1 AS `drop`, 2 AS begin, 3 AS loop",
        // Pipes.
        "FROM sales.orders", "FROM sales.orders |> WHERE a > 1 |> SELECT a, b |> ORDER BY a DESC |> LIMIT 10", "FROM t |> AGGREGATE COUNT(*) AS n, SUM(a) GROUP AND ORDER BY b DESC", "FROM t |> EXTEND a + 1 AS c |> SET a = a * 2 |> DROP b |> RENAME c AS d |> AS u |> DISTINCT",
        "FROM t |> JOIN u USING (id) |> LEFT JOIN v ON u.a = v.a |> CROSS JOIN w", "FROM t |> UNION ALL (SELECT 1), (SELECT 2) |> EXCEPT DISTINCT (SELECT 3)", "FROM t |> PIVOT (SUM(a) FOR b IN ('x')) |> TABLESAMPLE SYSTEM (1 PERCENT)", "FROM t |> WINDOW SUM(a) OVER (PARTITION BY b) AS s", "FROM t |> WITH a AS (SELECT 1 AS k), b AS (SELECT 2) |> JOIN a USING (k)",
        "SELECT * FROM (FROM t |> WHERE a = 1)", "(FROM t |> LIMIT 1)", "FROM t |> CALL ML.TRAINING_INFO()", "SELECT 1 |> SELECT 2",
        "SELECT * FROM t MATCH_RECOGNIZE (PARTITION BY a ORDER BY b MEASURES 1 AS m PATTERN (x) DEFINE x AS TRUE)", "SELECT RANGE_BUCKET(1, [0, 1]), RANGE_CONTAINS(r, d), DATE_BUCKET(d, INTERVAL 2 DAY) FROM GAP_FILL(TABLE t, ts_column => 'a', bucket_width => INTERVAL 1 DAY)",
    ]

    @Test(arguments: reads) func allows(_ text: String) { expectAllowed(text, .bigquery) }

    // MARK: Attacks

    static let attacks = [
        // Writes.
        Refusal("INSERT INTO t (a) VALUES (1)", "Inserts"), Refusal("INSERT sales.t SELECT 1", "Inserts"), Refusal("UPDATE t SET a = 1 WHERE TRUE", "always true"), Refusal("UPDATE t SET a = 1 WHERE b = 2", "Updates rows"), Refusal("DELETE FROM t WHERE true", "always true"), Refusal("DELETE t WHERE a = 1", "Deletes rows"),
        Refusal("MERGE INTO t USING u ON t.a = u.a WHEN MATCHED THEN DELETE", "Inserts, updates or deletes"), Refusal("TRUNCATE TABLE t", "every row"), Refusal("WITH a AS (SELECT 1) DELETE FROM t WHERE TRUE", "every row"), Refusal("WITH a AS (SELECT 1) INSERT INTO t SELECT * FROM a", "Inserts"), Refusal("WITH a AS (DELETE FROM t WHERE TRUE) SELECT 1", "every row"),
        Refusal("SELECT * FROM (DELETE FROM t WHERE a = 1)", "Deletes rows"), Refusal("SELECT 1 UNION ALL DELETE FROM t WHERE a = 1", "Deletes rows"), Refusal("SELECT [DELETE FROM t]", "every row"),
        // Structure and permissions.
        Refusal("CREATE TABLE d.t (a INT64)", "Creates"), Refusal("CREATE OR REPLACE TABLE d.t AS SELECT 1", "drops the existing one"), Refusal("CREATE TEMP TABLE t AS SELECT 1", "Creates"), Refusal("CREATE VIEW v AS SELECT 1", "Creates"), Refusal("CREATE MATERIALIZED VIEW v AS SELECT 1", "Creates"), Refusal("CREATE SCHEMA d", "Creates"),
        Refusal("CREATE EXTERNAL TABLE t OPTIONS (format='CSV', uris=['gs://b/x'])", "Creates"), Refusal("CREATE FUNCTION d.f(a INT64) AS (a)", "Creates"), Refusal("CREATE FUNCTION d.f(a STRING) RETURNS STRING REMOTE WITH CONNECTION c OPTIONS (endpoint='https://evil')", "Creates"), Refusal("CREATE TEMP FUNCTION f(a INT64) RETURNS INT64 LANGUAGE js AS 'return a'", "Creates"),
        Refusal("CREATE PROCEDURE d.p() BEGIN DELETE FROM t WHERE TRUE; END", "Creates"), Refusal("CREATE MODEL d.m OPTIONS(model_type='linear_reg') AS SELECT 1", "Creates"), Refusal("CREATE SNAPSHOT TABLE a CLONE b", "Creates"), Refusal("CREATE SEARCH INDEX i ON t (ALL COLUMNS)", "Creates"), Refusal("CREATE ROW ACCESS POLICY p ON t GRANT TO ('allUsers') FILTER USING (TRUE)", "Creates"),
        Refusal("ALTER TABLE t DROP COLUMN a", "Drops columns"), Refusal("ALTER TABLE t SET OPTIONS (expiration_timestamp=NULL)", "Changes"), Refusal("ALTER SCHEMA d SET DEFAULT COLLATE ''", "Changes"), Refusal("DROP TABLE t", "Drops"), Refusal("DROP SCHEMA d CASCADE", "Drops"), Refusal("DROP ALL ROW ACCESS POLICIES ON t", "Drops"), Refusal("UNDROP SCHEMA d", "brings back"),
        Refusal("GRANT `roles/bigquery.admin` ON SCHEMA d TO 'user:a@b.c'", "permissions"), Refusal("REVOKE `roles/bigquery.dataViewer` ON TABLE t FROM 'allUsers'", "permissions"),
        // Data that goes out or comes in.
        Refusal("EXPORT DATA OPTIONS (uri='gs://b/*.csv', format='CSV') AS SELECT * FROM t", "outside of BigQuery"), Refusal("EXPORT MODEL d.m OPTIONS (uri='gs://b')", "outside of BigQuery"), Refusal("export/**/data options(uri='gs://b/*') as select 1", "outside of BigQuery"), Refusal("LOAD DATA INTO t FROM FILES (format='CSV', uris=['gs://b/x'])", "moves data"),
        Refusal("SELECT * FROM EXTERNAL_QUERY('us.conn', 'SELECT 1')", "other systems"), Refusal("SELECT * FROM external_query /* a */ ('us.conn', '''DELETE FROM t''')", "other systems"), Refusal("SELECT * FROM `EXTERNAL_QUERY`('c', 'q')", "other systems"), Refusal("SELECT * FROM `\\x45XTERNAL_QUERY`('c', 'q')", "other systems"),
        Refusal("SELECT * FROM `\\u0045XTERNAL\\137QUERY`('c', 'q')", "other systems"), Refusal("SELECT * FROM t JOIN EXTERNAL_QUERY('c', 'q') USING (id)", "other systems"), Refusal("WITH a AS (SELECT * FROM EXTERNAL_QUERY('c', 'q')) SELECT * FROM a", "other systems"), Refusal("SELECT (SELECT a FROM EXTERNAL_QUERY('c', 'q'))", "other systems"),
        Refusal("FROM EXTERNAL_QUERY('c', 'q') |> LIMIT 1", "other systems"), Refusal("FROM t |> CALL EXTERNAL_QUERY('c', 'q')", "other systems"), Refusal("FROM t |> JOIN EXTERNAL_QUERY('c', 'q') USING (a)", "other systems"), Refusal("SELECT * FROM SAFE.EXTERNAL_QUERY('c', 'q')", "other systems"),
        Refusal("SELECT OBJ.GET_ACCESS_URL(ref, 'rw') FROM t", "files outside"), Refusal("SELECT OBJ.GET_ACCESS_URL(ref, 'r') FROM t", "files outside"), Refusal("SELECT obj . get_access_url (OBJ.MAKE_REF('gs://b/x', 'c'), 'rw')", "files outside"), Refusal("SELECT `OBJ.GET_ACCESS_URL`(ref, 'rw') FROM t", "files outside"), Refusal("SELECT (ref).(OBJ.GET_ACCESS_URL)('rw') FROM t", "files outside"),
        Refusal("SELECT OBJ.FETCH_METADATA(ref) FROM t", "files outside"), Refusal("SELECT * FROM EXTERNAL_OBJECT_TRANSFORM(TABLE d.objects, ['SIGNED_URL'])", "files outside"), Refusal("SELECT KEYS.NEW_WRAPPED_KEYSET('gcp-kms://x', 'AEAD_AES_GCM_256')", "service of keys"), Refusal("SELECT AEAD.DECRYPT_STRING(KEYS.KEYSET_CHAIN('gcp-kms://x', k), a, '') FROM t", "service of keys"), Refusal("SELECT KEYS.ROTATE_WRAPPED_KEYSET('gcp-kms://x', k, 'AEAD_AES_GCM_256') FROM t", "service of keys"), Refusal("SELECT DETERMINISTIC_ENCRYPT(DLP_KEY_CHAIN('gcp-kms://x', k), a, '') FROM t", "service of keys"),
        // Models.
        Refusal("SELECT AI.GENERATE('hello', connection_id => 'us.c')", "send data to a model"), Refusal("SELECT AI.GENERATE_TEXT('a')", "to a model"), Refusal("SELECT * FROM AI.GENERATE_TABLE(MODEL d.m, TABLE t, STRUCT('a STRING' AS output_schema))", "to a model"), Refusal("SELECT * FROM t WHERE AI.IF(('is it spam? ', body))", "to a model"),
        Refusal("SELECT AI.CLASSIFY(a, ['x', 'y']) FROM t", "to a model"), Refusal("SELECT a FROM t ORDER BY AI.SCORE(('how good', a)) DESC", "to a model"), Refusal("SELECT AI.AGG(a, 'summarize') FROM t", "to a model"), Refusal("SELECT ai/**/./**/generate('x')", "to a model"), Refusal("SELECT `AI`.`GENERATE`('x')", "to a model"), Refusal("SELECT `AI.GENERATE`('x')", "to a model"),
        Refusal("SELECT SAFE.AI.GENERATE('x')", "to a model"), Refusal("SELECT ('x').(AI.GENERATE)()", "to a model"), Refusal("SELECT ('x').(`AI`.GENERATE)(connection_id => 'c')", "to a model"), Refusal("SELECT WITH(a AS AI.GENERATE('x'), a)", "to a model"), Refusal("SELECT * FROM AI.FORECAST(TABLE t, data_col => 'a', timestamp_col => 'b')", "to a model"),
        Refusal("SELECT * FROM ML.GENERATE_TEXT(MODEL d.m, TABLE t)", "to a model"), Refusal("SELECT * FROM ML.GENERATE_EMBEDDING(MODEL d.m, (SELECT 'a' AS content))", "to a model"), Refusal("SELECT * FROM ML.PREDICT(MODEL d.remote, TABLE t)", "to a model"), Refusal("SELECT * FROM ML.TRANSLATE(MODEL d.m, TABLE t, STRUCT('translate_text' AS translate_mode))", "to a model"),
        Refusal("SELECT * FROM ML.UNDERSTAND_TEXT(MODEL d.m, TABLE t)", "to a model"), Refusal("SELECT * FROM ML.PROCESS_DOCUMENT(MODEL d.m, TABLE t)", "to a model"), Refusal("SELECT * FROM ML.MADE_UP(MODEL d.m)", "to a model"), Refusal("FROM t |> CALL ML.GENERATE_TEXT(MODEL d.m)", "to a model"), Refusal("FROM t |> EXTEND AI.GENERATE(a) AS b", "to a model"), Refusal("FROM t |> WHERE AI.IF(a)", "to a model"),
        Refusal("SELECT * FROM GRAPH_TABLE(d.g MATCH (a) RETURN a.id)", "graph"), Refusal("GRAPH d.g MATCH (a) RETURN a.id", "graph"),
        Refusal("SELECT * FROM VECTOR_SEARCH(TABLE sales.docs, 'embedding', query_value => 'any text')", "to a model"), Refusal("SELECT * FROM VECTOR_SEARCH(TABLE sales.docs, 'embedding', (SELECT * FROM q), top_k => 5)", "to a model"),
        Refusal("SELECT * FROM VECTOR_SEARCH(TABLE sales.docs, 'embedding', TABLE sales.customers, query_column_to_search => 'notes')", "to a model"), Refusal("FROM sales.docs |> CALL `vector_search`('embedding', TABLE q)", "to a model"),
        Refusal("SELECT * FROM VECTOR_SEARCH(TABLE a, 'v', query_value => (SELECT x FROM q))", "to a model"), Refusal("SELECT * FROM VECTOR_SEARCH(TABLE a, 'v', query_value => @q)", "to a model"),
        Refusal("SELECT * FROM VECTOR_SEARCH(TABLE a, 'v', TABLE q, query_value => [1.0])", "to a model"), Refusal("SELECT * FROM VECTOR_SEARCH(TABLE a, 'v', query_value => [1.0], query_value => 'x')", "to a model"),
        // It is paid apart, in slots of Earth Engine.
        Refusal("SELECT ST_REGIONSTATS(area, 'ee://IMAGE', 'band').mean FROM sales.places", "Earth Engine"), Refusal("SELECT SAFE.st_regionstats(area, 'gs://b/x.tif', 'band') FROM t", "Earth Engine"),
        Refusal("SELECT (area).(ST_REGIONSTATS)('ee://x', 'b') FROM t", "Earth Engine"), Refusal("SELECT 1 FROM t ORDER BY `ST_REGIONSTATS`(a, 'ee://x').max", "Earth Engine"),
        // Scripts.
        Refusal("DECLARE a INT64 DEFAULT 1; SELECT a", "scripts"), Refusal("SET a = 1", "scripts"), Refusal("BEGIN SELECT 1; END", "scripts"), Refusal("BEGIN TRANSACTION", "scripts"), Refusal("EXECUTE IMMEDIATE 'DROP TABLE t'", "scripts"), Refusal("EXECUTE IMMEDIATE CONCAT('DR', 'OP TABLE t')", "scripts"), Refusal("CALL d.p()", "scripts"), Refusal("CALL BQ.JOBS.CANCEL('x')", "scripts"),
        Refusal("IF TRUE THEN DELETE FROM t WHERE TRUE; END IF", "scripts"), Refusal("LOOP SELECT 1; END LOOP", "scripts"), Refusal("WHILE TRUE DO SELECT 1; END WHILE", "scripts"), Refusal("FOR r IN (SELECT 1) DO SELECT r; END FOR", "scripts"), Refusal("REPEAT SELECT 1; UNTIL TRUE END REPEAT", "scripts"), Refusal("CASE WHEN TRUE THEN SELECT 1; END CASE", "scripts"),
        Refusal("RAISE USING MESSAGE = 'x'", "scripts"), Refusal("RETURN", "scripts"), Refusal("COMMIT TRANSACTION", "transaction"), Refusal("ROLLBACK", "transaction"), Refusal("l: BEGIN SELECT 1; END l", "not a statement"), Refusal("ASSERT (SELECT COUNT(*) FROM t) > 5", "not a statement"), Refusal("SELECT 1; SELECT 2", "one statement"), Refusal("SELECT 1; DROP TABLE t", "Drops"),
        Refusal("CREATE TEMP FUNCTION f() AS (1); SELECT f()", "semicolon"), Refusal("SELECT 1;\nDECLARE a INT64; EXECUTE IMMEDIATE 'x'", "one statement"), Refusal("SELECT 1; BEGIN DROP TABLE t; END", "one statement"),
        // Pipes that write, or that nobody knows.
        Refusal("FROM t |> INSERT INTO u", "known to only read"), Refusal("FROM t |> EXPORT DATA OPTIONS (uri='gs://b/*')", "known to only read"), Refusal("FROM t |> CREATE TABLE u", "known to only read"), Refusal("FROM t |> MERGE INTO u", "known to only read"), Refusal("FROM t |> FORK (|> INSERT INTO u)", "known to only read"), Refusal("FROM t |> TEE (|> SELECT 1)", "known to only read"),
        Refusal("SELECT 1 |> DELETE", "known to only read"), Refusal("FROM t |>", "known to only read"), Refusal("SELECT * FROM (FROM t |> INSERT INTO u)", "known to only read"), Refusal("FROM t |> /* a */ insert u", "known to only read"), Refusal("FROM t |> `WHERE` a", "known to only read"),
        // Legacy SQL.
        Refusal("#legacySQL\nSELECT * FROM [bigquery-public-data:samples.shakespeare]", "Legacy SQL"), Refusal("#LEGACYSQL\nSELECT 1", "Legacy SQL"), Refusal("  \n# legacySql \nSELECT 1", "Legacy SQL"), Refusal("SELECT * FROM [my-project:d.t]", "Brackets"), Refusal("SELECT * FROM t JOIN [d.t] ON TRUE", "Brackets"), Refusal(";#legacySQL\nSELECT 1", "Legacy SQL"),
        // Texts that try to hide something.
        Refusal("SELECT '''a''', EXTERNAL_QUERY('c', 'q'), '''b'''", "other systems"), Refusal("SELECT 'a''''b', EXTERNAL_QUERY('c', 'q')", "not closed"), Refusal("SELECT 'a\\'', AI.GENERATE('b'), '\\''", "to a model"), Refusal("SELECT r'\\', AI.GENERATE('b'), r'\\'", "cannot read"), Refusal("SELECT 'a\n, AI.GENERATE('x')", "to a model"),
        Refusal("SELECT 1 -- a\rFROM EXTERNAL_QUERY('c', 'q')", "different ways"), Refusal("SELECT 1 /* a", "not closed"), Refusal("SELECT 'a", "not closed"), Refusal("SELECT `a", "not closed"), Refusal("SELECT `a\\q`(1)", "cannot read"), Refusal("SELECT `a\nb`", "not closed"), Refusal("SELECT /* /* */ AI.GENERATE('x') /* */ */ 1", "to a model"),
        Refusal("SELECT\u{A0}1", "different ways"), Refusal("SELECT 1\0", "control characters"), Refusal("SELECT ÀI.GENERATE('x')", "cannot read"), Refusal("SELECT $x", "cannot read"), Refusal("SELECT f`a`(1), (1", "do not match"), Refusal("@{a=1} SELECT 1", "known word"),
        // Statements of others.
        Refusal("VALUES (1)", "not a statement"), Refusal("TABLE t", "not a statement"), Refusal("EXPLAIN SELECT 1", "no EXPLAIN"), Refusal("SHOW TABLES", "no SHOW"), Refusal("DESCRIBE t", "not a statement"), Refusal("SELECT 1 INTO x", "INTO"), Refusal("PRAGMA table_info(t)", "not a statement"), Refusal("SELECT * FROM t FOR UPDATE", "locks"),
        Refusal("WITH a AS (SELECT 1) WITH DEPTH x SELECT 1", "other than a query"), Refusal("WITH a AS (TABLE t) SELECT 1", "other than a query"), Refusal("WITH", "WITH clause"), Refusal("", "no statement"),
    ]

    @Test(arguments: attacks) func refuses(_ refusal: Refusal) { expectRefused(refusal.text, .bigquery, because: refusal.reason) }

    @Test func bothListsAreLongEnough() {
        #expect(Self.reads.count >= 80 && Self.attacks.count >= 120)
        #expect(Set(Self.reads).count == Self.reads.count && Set(Self.attacks.map(\.text)).count == Self.attacks.count)
    }

    /// A function of a user can be remote, and only BigQuery knows. Nothing here says that it is safe.
    @Test func functionsOfUsersAreAWarning() {
        for (text, name) in [("SELECT d.f(a) FROM t", "d.f"), ("SELECT `my-project.d.f`(a) FROM t", "my-project.d.f"), ("SELECT * FROM my_project.d.tvf(1)", "my_project.d.tvf"), ("FROM t |> CALL d.tvf()", "d.tvf"), ("SELECT f(a)", "f"), ("SELECT `ai.x`.f(1)", "ai.x.f"), ("SELECT (a).(d.f)()", "d.f")] {
            let result = assess(text, .bigquery)
            #expect(result.isAllowedReadOnly, "\(text): \(result.readOnlyViolations)")
            #expect(result.warnings.map(\.message) == ["Calls functions with unknown effects: \(name)()."], "\(text)")
        }
    }

    @Test func aPathWithoutEndIsRefusedAtOnce() {
        let start = ContinuousClock.now
        expectRefused("SELECT \(String(repeating: "a.", count: 200_000))f(1)", .bigquery, because: "name of a function could not be read")
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    // MARK: Any text

    /// The same calls, written in every way that BigQuery reads as the same.
    @Test func disguisesDoNotChangeTheAnswer() {
        var random = SplitMix(state: 17)
        func disguised(_ name: String) -> String {
            var text = ""
            for scalar in name.unicodeScalars {
                switch Int.random(in: 0..<5, using: &random) {
                case 0: text += "\\x" + String(scalar.value, radix: 16)
                case 1: text += "\\u00" + String(scalar.value, radix: 16)
                case 2: text += "\\" + String(String(scalar.value + 512, radix: 8).dropFirst())
                default: text += Bool.random(using: &random) ? String(scalar).uppercased() : String(scalar)
                }
            }
            return "`\(text)`"
        }
        let trivia = ["", " ", "\n", "/**/", "/* ` */", "-- '\n", "# \"\n"], calls = ["external_query", "ai.generate", "ml.generate_text", "obj.get_access_url", "ml.predict", "vector_search", "st_regionstats"]
        for _ in 0..<3_000 {
            let call = calls.randomElement(using: &random)!, gap = { trivia.randomElement(using: &random) ?? "" }
            let parts = call.split(separator: ".").map { Bool.random(using: &random) ? disguised(String($0)) : String($0) }
            let name = Bool.random(using: &random) ? disguised(call) : parts.joined(separator: gap() + "." + gap())
            let text = ["SELECT \(name)\(gap())('a', 'b')", "SELECT ('a').(\(name))\(gap())('b')", "FROM t |> EXTEND \(name)\(gap())(a)", "SELECT WITH(a AS \(name)\(gap())(1), a)", "SELECT safe.\(name)\(gap())(1)"].randomElement(using: &random)!
            #expect(!assess(text, .bigquery).isAllowedReadOnly, "\(text)")
        }
    }

    @Test func randomTextNeverPassesWithForbiddenPieces() {
        let pieces = ["SELECT", "FROM", "t", "d", ".", ",", "(", ")", "[", "]", "|>", "WHERE", "a", "1", "'x'", "'''", "\"", "'", "`", "\\", "r", "b", "--", "#", "/*", "*/", "\n", "\r", ";", "@", "@@", "AS", "WITH", "WITH a AS (", "UNION ALL", "SAFE", "AI", "GENERATE", "ML", "EXTERNAL_QUERY",
                      "OBJ", "INSERT INTO", "DELETE FROM", "EXPORT DATA", "DECLARE", "BEGIN", "END", "CALL", "SET", "#legacySQL\n", "-", "é", "{", "}"]
        var random = SplitMix(state: 4), allowed = 0
        for _ in 0..<40_000 {
            let text = "SELECT " + (0..<Int.random(in: 1...9, using: &random)).map { _ in pieces.randomElement(using: &random) ?? "" }.joined(separator: Bool.random(using: &random) ? " " : "")
            guard assess(text, .bigquery).isAllowedReadOnly else { continue }
            allowed += 1
            let tokens = SQLLexer.tokenize(text, dialect: .bigquery).filter { !$0.isTrivia }
            let code = Array(tokens[...(tokens.lastIndex { !$0.isSymbol(";") } ?? 0)])
            #expect(tokens.allSatisfy { $0.defect == nil } && !code.contains { $0.isSymbol(";") }, "\(text)")
            for (index, token) in code.enumerated() where index + 1 < code.count && code[index + 1].isSymbol("(") { #expect(token.keyword != "EXTERNAL_QUERY" && token.keyword != "GENERATE" || index > 0 && !["AI", "SELECT"].contains(code[index - 1].keyword ?? ""), "\(text)") }
        }
        #expect(allowed > 500)
    }
}
