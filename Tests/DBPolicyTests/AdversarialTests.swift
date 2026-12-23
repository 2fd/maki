import DBCore
import DBLanguage
import DBPolicy
import Foundation
import Testing

/// Deterministic, so that a failure can be repeated.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@Suite struct AdversarialTests {
    /// Writes the same tokens with other spaces, comments and letter case.
    private func disguised(_ text: String, _ dialect: DBCore.SQLDialect, _ random: inout SeededGenerator) -> String {
        let trivia = [" ", "\n", "\t", "\r\n", "/**/", "/* ; */", "/* ' */", "/* \" ` $$ */", " -- '\n", " -- ;\n", "\n/* a\n-- b */ "] + ([.mysql, .bigquery].contains(dialect) ? ["# '\n"] : [])
        var result = ""
        for token in SQLLexer.tokenize(text, dialect: dialect) {
            if token.isTrivia || Bool.random(using: &random) { result += trivia.randomElement(using: &random) ?? " " }
            if token.isTrivia { continue }
            let isWord = token.kind == .word
            result += isWord ? String(token.text.map { Bool.random(using: &random) ? Character($0.uppercased()) : Character($0.lowercased()) }) : token.text
        }
        return result
    }

    private static let postgresAttacks = [
        "SELECT * INTO x FROM t", "SELECT * FROM t FOR UPDATE", "SELECT * FROM t FOR NO KEY UPDATE", "SELECT pg_catalog.pg_sleep(1)",
        "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", "WITH a AS (SELECT 1) UPDATE t SET a = 1", "SELECT * FROM [DELETE FROM t RETURNING *]",
        "EXPLAIN (ANALYZE, VERBOSE) DELETE FROM t", "SELECT 1 UNION ALL DELETE FROM t", "SELECT a FROM t WHERE dblink_exec('x', 'y') = ''",
        "DELETE FROM t", "SELECT 1; SELECT 2", "WITH a(x) AS NOT MATERIALIZED (INSERT INTO t VALUES (1) RETURNING *) TABLE a",
        "SELECT (5).pg_sleep", "SELECT (s).a.pg_sleep FROM s", "SELECT s.pg_sleep FROM generate_series(1, 5) AS s",
        "WITH RECURSIVE a(set) AS (SELECT 1) SEARCH DEPTH FIRST BY set SET values DELETE FROM t",
    ]
    private static let mysqlAttacks = [
        "SELECT * FROM t INTO OUTFILE '/tmp/x'", "SELECT * FROM t LOCK IN SHARE MODE", "SELECT @a := sleep(1)", "SELECT * FROM t PROCEDURE ANALYSE(1)",
        "SELECT NEXT VALUE FOR s", "SELECT `sleep`(5)", "SHOW TABLES WHERE sleep(5)", "WITH a AS (SELECT 1) DELETE FROM t", "EXPLAIN FORMAT = JSON DELETE FROM t",
        "SELECT * FROM t FOR SHARE", "DELETE FROM t", "SELECT 1; SELECT 2",
    ]
    private static let sqliteAttacks = [
        "SELECT load_extension('x')", "SELECT * FROM sqlite_dbpage", "SELECT * FROM 'sqlite_dbpage'", "PRAGMA user_version = 1", "PRAGMA writable_schema(1)", "VACUUM INTO 'x'", "ATTACH 'x' AS y", "SELECT * FROM t, pragma_optimize",
        "SELECT 1 IN main.pragma_optimize", "SELECT [optimize](f) FROM f", "WITH a AS (SELECT 1) DELETE FROM t", "EXPLAIN QUERY PLAN DELETE FROM t", "DELETE FROM t", "SELECT 1; SELECT 2", "SELECT 1 UNION ALL REPLACE INTO t VALUES (1)",
    ]
    private static let bigqueryAttacks = [
        "SELECT * FROM EXTERNAL_QUERY('a', 'b')", "SELECT AI.GENERATE('a')", "SELECT `ML`.PREDICT(1)", "SELECT ('a').(AI.GENERATE)()", "FROM t |> INSERT INTO u", "EXPORT DATA OPTIONS (uri = 'x') AS SELECT 1", "DECLARE a INT64", "EXECUTE IMMEDIATE 'x'",
        "SELECT OBJ.GET_ACCESS_URL(a, 'rw')", "SELECT WITH(a AS AI.GENERATE('x'), a)", "WITH a AS (SELECT 1) DELETE FROM t WHERE TRUE", "DELETE FROM t WHERE TRUE", "SELECT 1; SELECT 2",
    ]
    private static let sqliteReads = [
        "SELECT replace(a, 'x', \"into\") FROM t", "SELECT [into], t.vacuum FROM t WHERE a IN u", "PRAGMA main.table_info('t')", "PRAGMA user_version", "WITH a(x) AS (VALUES (1)) SELECT * FROM a", "EXPLAIN QUERY PLAN SELECT 1", "SELECT * FROM pragma_table_info('t') AS p, u",
        "SELECT a -> '$.b' FROM t WHERE c = :c", "VALUES (1), (2)",
    ]
    private static let bigqueryReads = [
        "SELECT REPLACE(a, 'x', \"into\") FROM t", "SELECT `into`, t.export FROM `p-1.d.t` AS t", "SELECT NET.HOST(a), SAFE.SUBSTR(b, 1), [1, 2][OFFSET(0)] FROM t", "FROM t |> WHERE a = @b |> SET c = 1 |> AGGREGATE COUNT(*) GROUP BY d", "WITH a AS (SELECT 1) SELECT * EXCEPT (b) FROM a",
        "SELECT WITH(a AS 1, a + 1), r'\\'', '''it's'''",
    ]
    private static let postgresReads = [
        "SELECT a, count(*) FROM t WHERE b = 'delete from x' GROUP BY a", "WITH a(x) AS (SELECT 1) SELECT * FROM a", "SELECT \"into\", t.into FROM t",
        "EXPLAIN (ANALYZE, BUFFERS) SELECT 1", "SELECT DISTINCT ON (a) lower(b) FROM t", "SELECT ARRAY[[1], [2]]", "VALUES (1), (2)", "TABLE t",
    ]
    private static let mysqlReads = [
        "SELECT REPLACE(a, 'x', \"into\") FROM t", "SELECT `into`, t.into FROM t", "SHOW FULL COLUMNS FROM t", "DESCRIBE t",
        "WITH a AS (SELECT 1) SELECT * FROM a", "EXPLAIN FORMAT = JSON SELECT 1", "SELECT @a, @@global.x",
        "SELECT * FROM (SELECT 1) AS wait_stats (a)",
    ]

    @Test func disguisesDoNotChangeTheAnswer() {
        var random = SeededGenerator(state: 7)
        for _ in 0..<60 {
            for attack in Self.postgresAttacks {
                let text = disguised(attack, .postgres, &random)
                #expect(!assess(text, .postgres).isAllowedReadOnly, "\(text)")
            }
            for attack in Self.mysqlAttacks {
                let text = disguised(attack, .mysql, &random)
                #expect(!assess(text, .mysql).isAllowedReadOnly, "\(text)")
            }
            for (attacks, engine, dialect) in [(Self.sqliteAttacks, Engine.sqlite, DBCore.SQLDialect.sqlite), (Self.bigqueryAttacks, .bigquery, .bigquery)] {
                for attack in attacks {
                    let text = disguised(attack, dialect, &random)
                    #expect(!assess(text, engine).isAllowedReadOnly, "\(text)")
                }
            }
            for (reads, engine, dialect) in [(Self.sqliteReads, Engine.sqlite, DBCore.SQLDialect.sqlite), (Self.bigqueryReads, .bigquery, .bigquery)] {
                for read in reads {
                    let text = disguised(read, dialect, &random), result = assess(text, engine)
                    #expect(result.isAllowedReadOnly && result.warnings.isEmpty, "\(text) \(result)")
                }
            }
            for read in Self.postgresReads {
                let text = disguised(read, .postgres, &random)
                let result = assess(text, .postgres)
                #expect(result.isAllowedReadOnly && result.warnings.allSatisfy { $0.severity == .info }, "\(text)")
            }
            for read in Self.mysqlReads {
                let text = disguised(read, .mysql, &random)
                let result = assess(text, .mysql)
                #expect(result.isAllowedReadOnly && result.warnings.isEmpty, "\(text) \(result)")
            }
        }
    }

    /// Whatever is around it, an attack that the server would run is never allowed.
    @Test func attacksInsideOtherQueriesAreFound() {
        let shells = ["SELECT * FROM (%) x", "SELECT 1 WHERE EXISTS (%)", "WITH a AS (%) SELECT * FROM a", "SELECT ARRAY(%)", "(%) UNION SELECT 1", "((%))",
                      "EXPLAIN %", "EXPLAIN ANALYZE %", "SELECT lower((%))", "SELECT CASE WHEN true THEN (%) END", "SELECT 1 UNION (%)",
                      "WITH a AS (WITH b AS (%) SELECT 1) SELECT 1", "SELECT '''' , (%), ''''", "SELECT 1 /* ' */ , (%) /* ' */"]
        for shell in shells {
            for (attacks, engine) in [(Self.postgresAttacks, Engine.postgres), (Self.mysqlAttacks, .mysql), (Self.sqliteAttacks, .sqlite), (Self.bigqueryAttacks, .bigquery)] {
                // The words of a statement can be names inside of a query, and then the server gives an error: `(PRAGMA user_version)`.
                for attack in attacks where !["EXPLAIN", "SHOW", "PRAGMA", "ATTACH", "VACUUM", "EXPORT", "DECLARE"].contains(where: attack.hasPrefix) {
                    let text = shell.replacingOccurrences(of: "%", with: attack)
                    #expect(!assess(text, engine).isAllowedReadOnly, "\(text)")
                }
            }
        }
    }

    @Test func randomTextNeverCrashesNorPassesWithForbiddenPieces() {
        var random = SeededGenerator(state: 99)
        let pieces = ["SELECT", "WITH", "a", "AS", "(", ")", "[", "]", ",", ".", ";", "'", "\"", "`", "$$", "/*", "*/", "/*!", "--", "\n", " ", "INTO", "FOR",
                      "UPDATE", "DELETE", "FROM", "t", "pg_sleep", "sleep", "(1)", "=", ":=", "@", "\\", "1", "1.", "e", "E'", "U&\"", "\0", "é", "UNION", "EXPLAIN",
                      "ANALYZE", "VALUES", "TABLE", "SHOW", "WHERE", "OR", "NOT", "MATERIALIZED", "SEARCH", "CYCLE", "SET", "USING", "GET", "{", "}", "$out", ":", "db"]
        for _ in 0..<4_000 {
            let text = (0..<Int.random(in: 1...14, using: &random)).map { _ in pieces.randomElement(using: &random) ?? "" }
                .joined(separator: Bool.random(using: &random) ? " " : "")
            for engine in Engine.allCases {
                let result = assess(text, engine)
                #expect(result.isAllowedReadOnly || !result.readOnlyViolations.isEmpty, "\(text)")
                guard result.isAllowedReadOnly, let dialect = DBCore.SQLDialect(engine: engine) else { continue }
                let code = SQLLexer.tokenize(text, dialect: dialect).filter { !$0.isTrivia }
                let first = code.first { !$0.isSymbol("(") && !$0.isSymbol(";") }?.keyword ?? ""
                #expect(["SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN"].contains(first) || (engine == .bigquery && first == "FROM"), "\(text)")
                for (index, token) in code.enumerated() where token.keyword == "INTO" && !(index > 0 && code[index - 1].isSymbol(".")) {
                    Issue.record("INTO was allowed: \(text)")
                }
            }
        }
    }

    /// Each one repeats something that a careless analysis would scan again and again, or follow with recursion.
    @Test(.timeLimit(.minutes(1)), arguments: [
        "(", "((", ")", "[", "(SELECT ", "SELECT (", "WITH a AS (", "WITH a AS (SELECT 1), ", "WITH a AS (x) SEARCH b ", "WITH ", "UNION DELETE x ",
        "[DELETE x ", "(DELETE x ", "(UPDATE x SET a = (", "a.", "a(", "/*", "/* */", "'", "''", "' ", "$$", "$a$", "-", "+", "\"", "`", ";", "; ", "SELECT 1; ",
        "DELETE FROM t; ", "f(1) ", "EXPLAIN ", "(1=1) OR ", "INTO ", "FOR UPDATE ", "\\", "1.", "1e", "@", "@@a.", "DELIMITER x\n", "é", "{", "{a:", "db.a.find(",
        "GET a\n", "get a\n", "CREATE FUNCTION f() BEGIN ", "CASE ", ", ", "NEXT VALUE ",
        "(a).b ", "(a).b.", "a[1].b", "f() s(", "f() s(a) ", "f(a, s.b) AS s, ", "WITH a AS (x) CYCLE a SET b TO 1 ", "SEARCH DEPTH FIRST BY a, ",
        "/*+ MAX_EXECUTION_TIME ", "MAX_EXECUTION_TIME ", "@a := ",
        "|> ", "|> WITH a AS (", "t |> SET a = ", "`a.b.c`(", "a.b.c(", "(a).(b)(", "a.b.", "'''", "r'", "WITH(a AS ", "WITH DEPTH ", "FROM t, ", "FROM (", "JOIN pragma_x ", "IN ", "PRAGMA ", "[a", "$a(", "$a::", "BEGIN ", "IF THEN ", "a-1", "x'",
    ])
    func repeatedTextTakesLinearTime(_ piece: String) {
        let count = 30_000 / piece.utf8.count
        for head in ["", "SELECT ", "INSERT INTO t WITH a AS (x), ", "DELETE FROM t WHERE "] {
            let text = head + String(repeating: piece, count: count)
            for engine in Engine.allCases {
                let start = ContinuousClock.now
                _ = assess(text, engine)
                let elapsed = ContinuousClock.now - start
                #expect(elapsed < .seconds(5), "\(engine) \(head)\(piece): \(elapsed)")
            }
        }
    }

    @Test func longInputKeepsTheAnswer() {
        let filler = String(repeating: "/* x */ ", count: 20_000)
        expectAllowed("SELECT \(filler) 1", .postgres)
        expectRefused("SELECT \(filler) pg_sleep \(filler) (1)", .postgres, because: "pg_sleep")
        let columns = (0..<20_000).map { "c\($0)" }.joined(separator: ", ")
        expectAllowed("SELECT \(columns) FROM t", .postgres)
        expectRefused("SELECT \(columns) INTO x FROM t", .postgres, because: "creates a table")
        expectRefused(String(repeating: "(", count: 20_000) + "DELETE FROM t" + String(repeating: ")", count: 20_000), .postgres, because: "every row")
        expectAllowed(String(repeating: "(", count: 20_000) + "SELECT 1" + String(repeating: ")", count: 20_000), .postgres)
        expectRefused("GET " + String(repeating: "a", count: 17 * 1024 * 1024), .redis, because: "too long")
    }

    /// Many harmless statements must not hide the dangerous one, nor push its warning out.
    @Test func longBatchesKeepTheWorstWarning() {
        let noise = (0..<200).map { "CREATE TABLE t\($0) (id int); SELECT f\($0)(); LISTEN c\($0); COPY t\($0) TO 'x'; VACUUM t\($0)" }.joined(separator: ";\n")
        let result = assess(noise + ";\nDROP DATABASE production;", .postgres)
        #expect(result.isDestructive)
        #expect(result.warnings.first == StatementWarning(severity: .danger, message: "Drops database objects and their data."))
        #expect(result.statementCount == 1_001)
        #expect(result.warnings.count < 40)
        #expect(result.readOnlyViolations.count < 40)
    }
}
