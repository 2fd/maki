import DBCore
import DBDemo
import Testing

@Suite("Demo SQL: execute", .timeLimit(.minutes(1)))
struct SQLExecuteTests {
    private func run(_ text: String, _ engine: Engine = .postgres, readOnly: Bool = false, limit: Int? = nil) async throws -> [ResultSet] {
        try await open(engine, readOnly: readOnly).execute(text, options: ExecuteOptions(rowLimit: limit))
    }

    @Test func recognisesAFewStatements() async throws {
        let session = try await open(.postgres)
        let results = try await session.execute("""
        -- all of them; really
        SELECT * FROM "public"."users" LIMIT 5;
        select count(*) from orders; SELECT version() ;
        SELECT status, count(*) AS orders, sum(total) AS revenue FROM orders GROUP BY status ORDER BY revenue DESC;
        """, options: ExecuteOptions())
        #expect(results.count == 4)
        #expect(results[0].rows == (try await session.browse(BrowseRequest(object: table("users"), limit: 5)).rows))
        #expect(results[0].commandTag == "SELECT 5" && results[0].notices.isEmpty && !results[0].isTruncated)
        #expect(results[1].rows == [[.int(Int64(try await session.count(table("orders"), filter: .none).value))]])
        #expect(try results[2].texts("version").first?.hasPrefix("PostgreSQL") == true)
        #expect(try results[3].texts("orders").compactMap { Int($0) }.reduce(0, +) == 420)
        let revenue = try results[3].texts("revenue").compactMap(Double.init)
        #expect(revenue.count > 4 && revenue == revenue.sorted(by: >))
    }

    @Test func otherQueriesSayThatTheyAreSamples() async throws {
        for query in ["SELECT id FROM orders WHERE total > 5", "SELECT 1 + 1", "EXPLAIN SELECT * FROM orders", "WITH a AS (SELECT 1) SELECT * FROM users u"] {
            let result = try #require(try await run(query).first)
            #expect(!result.rows.isEmpty && !result.notices.isEmpty, "\(query)")
        }
    }

    @Test func rowLimitTruncates() async throws {
        let cut = try #require(try await run("SELECT * FROM orders", limit: 10).first)
        #expect(cut.rows.count == 10 && cut.isTruncated)
        let exact = try #require(try await run("SELECT * FROM orders LIMIT 10", limit: 10).first)
        #expect(exact.rows.count == 10 && !exact.isTruncated)
    }

    @Test func splitsOnlyAtRealSemicolons() async throws {
        #expect(try await run("SELECT ';' /* ; */ -- ;\n; ; SELECT \"a;b\"").count == 2)
        #expect(try await run(" ; -- nothing\n").isEmpty)
        #expect(try await run(String(repeating: "/* ", count: 20_000)).isEmpty)
        #expect(try await run(String(repeating: "SELECT x;", count: 5_000)).count == 5_000)
        // Quotes and comments that never close.
        for text in ["SELECT 'abc; SELECT 1", "SELECT 1 /* ; SELECT 2", "SELECT 1 --", "SELECT '"] { #expect(try await run(text).count == 1, "\(text)") }
    }

    @Test func errorsPointToTheirPosition() async throws {
        let text = "SELECT 'día 🌞'; SELECT * FROM  nowhere"
        let error = await failure { _ = try await run(text) }
        guard case .server(let missing)? = error else { Issue.record("expected a server error"); return }
        #expect(missing.code == "42P01")
        #expect(missing.position == text.utf16.count - "nowhere".utf16.count)

        guard case .server(let syntax)? = await failure({ _ = try await run("  SELEC 1") }) else { Issue.record("expected a server error"); return }
        #expect(syntax.code == "42601" && syntax.position == 2 && syntax.message.contains("SELEC"))
        #expect(serverCode(await failure { _ = try await run("(", .mysql) }) == "1064")
    }

    @Test func writesAreAcceptedWithoutEffect() async throws {
        let session = try await open(.postgres), before = try await session.count(table("orders"), filter: .none)
        let results = try await session.execute("DELETE FROM orders; DROP TABLE orders", options: ExecuteOptions())
        #expect(results.map(\.affectedRows) == [1, nil])
        #expect(results.allSatisfy { !$0.notices.isEmpty && $0.columns.isEmpty })
        #expect(try await session.count(table("orders"), filter: .none) == before)
    }

    @Test func readOnlySessions() async throws {
        #expect(try await run("SELECT * FROM users;", readOnly: true).count == 1)
        #expect(serverCode(await failure { _ = try await run("DELETE FROM users", readOnly: true) }) == "25006")
        #expect(serverCode(await failure { _ = try await run("DELETE FROM users", .mysql, readOnly: true) }) == "1792")
        #expect(await failure { _ = try await run("SELECT 1; SELECT 2", readOnly: true) }?.isUnsupported == true)
    }
}
