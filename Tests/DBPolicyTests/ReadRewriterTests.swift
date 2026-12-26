import DBCore
import DBPolicy
import Testing

/// RO-9: a server never gets the text of an agent that only reads.
struct ReadRewriterTests {
    private func rewritten(_ text: String, _ engine: Engine = .postgres) -> String? { try? ReadRewriter.rewritten(text, engine: engine) }

    @Test(arguments: [
        (.postgres, "-- why\nselect  a /* only */ from t;", "SELECT a FROM t"), (.postgres, "SELECT /*+ Set(a 1) */ 1", "SELECT 1"), (.postgres, "SELECT 'a -- b', $$ /* c */ $$", "SELECT 'a -- b', $$ /* c */ $$"),
        (.postgres, "EXPLAIN (ANALYZE) SELECT 1", "EXPLAIN (ANALYZE) SELECT 1"), (.postgres, "SHOW /* x */ myext.setting", "SHOW myext.setting"),
        (.sqlite, "SELECT 1 == 1", "SELECT 1 = 1"), (.mysql, "SHOW INDEX FROM shop.t -- why", "SHOW INDEX FROM shop.t"), (.mysql, "SELECT 'a\\\\', 'it\\'s'", "SELECT 'a\\\\', 'it\\'s'"),
        (.sqlite, "PRAGMA table_info(t) -- why", "PRAGMA table_info(t)"), (.sqlite, "SELECT [a b], \"c\" FROM t", "SELECT [a b], \"c\" FROM t"), (.bigquery, "# why\nSELECT r'\\d' FROM `p-1.d.t`", "SELECT R'\\d' FROM `p-1`.`d`.`t`"),
    ] as [(Engine, String, String)])
    func writesTheSameQuery(_ engine: Engine, _ text: String, _ expected: String) { #expect(rewritten(text, engine) == expected) }

    @Test func aLongQueryHasALineForEachClause() {
        let text = "SELECT id, total, created_at, customer FROM orders WHERE status = 'pending' AND total > 100 AND customer IS NOT NULL ORDER BY id"
        #expect(rewritten(text)?.hasPrefix("SELECT\n  id,\n  total,") == true)
        // Its lines are data, and they stay.
        let lines = "'one\n  two'"
        #expect(rewritten("SELECT * FROM (\(text)) x WHERE a = \(lines)")?.contains(lines) == true)
    }

    @Test(arguments: [
        (.postgres, "DELETE FROM t"), (.postgres, "SELECT 1; SELECT 2"), (.postgres, "SELECT * INTO z FROM t"), (.postgres, "SELECT * FROM t FOR UPDATE"), (.postgres, "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d"),
        (.postgres, "SELECT * FROM (SELECT * FROM t FOR SHARE) x"), (.postgres, "EXPLAIN ANALYZE DELETE FROM t"), (.postgres, "COPY t TO STDOUT"), (.postgres, "SET a = 1"), (.postgres, "CALL p()"), (.postgres, "COMMIT"),
        (.mysql, "INSERT INTO t VALUES (1)"), (.mysql, "SELECT 1 UNION SELECT 2 FOR UPDATE"), (.sqlite, "ATTACH 'x' AS y"), (.sqlite, "WITH a AS (SELECT 1) DELETE FROM t"), (.bigquery, "EXPORT DATA OPTIONS (uri = 'x') AS SELECT 1"),
    ] as [(Engine, String)])
    func refusesWhatIsNotARead(_ engine: Engine, _ text: String) {
        #expect { try ReadRewriter.rewritten(text, engine: engine) } throws: { if case ReadRewriter.Refusal.notARead = $0 { true } else if case ReadRewriter.Refusal.unreadable = $0 { true } else { false } }
    }

    /// The library reads these in its own way, and is happy with what it writes.
    /// MariaDB runs `/*M! … */`, which the library takes for a comment.
    @Test(arguments: [(.sqlite, "SELECT 0x1F", "0x1F"), (.postgres, "SELECT a == b", "=="), (.mysql, "SELECT 1 /*M! INTO OUTFILE 'x' */", nil), (.bigquery, "SELECT rb\"\\\"\"", nil)] as [(Engine, String, String?)])
    func refusesAChangeThatOnlyThisAppSees(_ engine: Engine, _ text: String, _ piece: String?) {
        #expect { try ReadRewriter.rewritten(text, engine: engine) } throws: {
            guard case ReadRewriter.Refusal.unstable(let found?) = $0 else { return false }
            return piece == nil || found == piece
        }
    }

    /// With a small stack, or without a limit, each of these would end the app.
    @Test(arguments: ["(", "NOT ", "- ", "f(", "ARRAY[", "(SELECT ", "CASE WHEN "]) func depthIsNotAProblem(_ open: String) {
        #expect(rewritten("SELECT " + String(repeating: open, count: 250_000 / open.utf8.count)) == nil)
    }

    @Test(arguments: ["+1", "::a", "[1]", " UNION SELECT 1", " AND a"]) func neitherIsLength(_ tail: String) {
        let count = 250_000 / tail.utf8.count
        #expect(rewritten("SELECT a" + String(repeating: tail, count: count)) != nil)
        #expect(rewritten("SELECT a" + String(repeating: tail, count: count * 2)) == nil)
    }

    @Test func theCommentsAreForTheUser() {
        #expect(ReadRewriter.comments(in: "-- For the report\nSELECT 1 /* of June */ + 2 /*+ a */ -- end\n--\n", engine: .postgres) == ["For the report", " of June ", "end"])
        #expect(ReadRewriter.comments(in: "# one\nSELECT '-- no'", engine: .mysql) == ["one"])
        #expect(!ReadRewriter.applies(to: .redis) && ReadRewriter.comments(in: "GET a", engine: .redis).isEmpty)
    }

    /// Everything that is allowed here and is written again has to be allowed again, and the attacks of the other suites end in the same place.
    @Test func whatItWritesIsStillARead() throws {
        for (texts, engine) in [(SQLiteCorpusTests.reads, Engine.sqlite), (BigQueryCorpusTests.reads, .bigquery)] {
            let written = texts.compactMap { rewritten($0, engine) }
            #expect(written.count * 10 >= texts.count * 7, "\(engine) \(written.count) of \(texts.count)")
            for text in written {
                #expect(assess(text, engine).isAllowedReadOnly, "\(text)")
                #expect(rewritten(text, engine) == text)
            }
        }
    }
}
