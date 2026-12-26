import DBCore
@testable import DBBigQuery
import Foundation
import Testing

private let address = ProcessInfo.processInfo.environment["MAKISQL_TEST_BIGQUERY_URL"].flatMap { $0.isEmpty ? nil : $0 }

/// Runs against the project in `MAKISQL_TEST_BIGQUERY_URL`, such as `bigquery://project/dataset?location=US&credentials_base64=…`, or without the last
/// part for the login of `gcloud`. The dataset is one where the account can create tables. It costs a few cents at most.
///
/// Besides the driver, it answers what no document says: see “Unknown” in the research about BigQuery.
@Suite("BigQuery: real service", .enabled(if: address != nil, "Set MAKISQL_TEST_BIGQUERY_URL to run these tests."), .serialized, .timeLimit(.minutes(3)))
struct RealServerTests {
    private let config: ConnectionConfig
    private let name = "dbq_test_" + String(UInt64.random(in: 0...UInt64.max), radix: 36)
    private let options = ExecuteOptions(rowLimit: 1000, timeout: .seconds(60))

    init() throws { config = try ConnectionStringParser.parse(try #require(address)).config }

    private func connect(_ purpose: SessionPurpose) async throws -> BigQuerySession {
        try #require(try await BigQueryDriver.connect(config: config, purpose: purpose, connectTimeout: .seconds(30)) as? BigQuerySession)
    }

    private func withTable(_ body: (BigQuerySession) async throws -> Void) async throws {
        let session = try await connect(person)
        _ = try await session.execute("CREATE TABLE \(name) (id INT64, name STRING) AS SELECT 1, 'a' UNION ALL SELECT 2, 'b'", options: options)
        let outcome: Result<Void, any Error>
        do { outcome = .success(try await body(session)) } catch { outcome = .failure(error) }
        _ = try await session.execute("DROP TABLE IF EXISTS \(name)", options: options)
        await session.close()
        try outcome.get()
    }

    @Test func theServerGuaranteesReadOnly() async throws {
        let session = try await connect(agent)
        #expect(await session.readOnlyGuarantee.isByServer)
        #expect(try await session.execute("SELECT 1 AS n", options: options).first?.rows == [[.int(1)]])
        #expect(try await !session.listSchemas().isEmpty)
        await session.close()
    }

    /// The token alone stops the statements that the gate also stops.
    @Test func theTokenRefusesEveryChange() async throws {
        try await withTable { _ in
            let reader = try await connect(agent)
            for text in ["DELETE FROM \(name) WHERE TRUE", "MERGE \(name) USING (SELECT 1 AS id) AS s ON FALSE WHEN NOT MATCHED THEN INSERT (id) VALUES (3)", "ALTER TABLE \(name) ADD COLUMN x INT64",
                         "BEGIN DELETE FROM \(name) WHERE TRUE; END", "CREATE TABLE \(name)_b (a INT64)"] {
                let call = RunningCall { _ in }, order = JobRunner.Order(text: text, location: config.bigQueryLocation ?? "US", timeout: .seconds(60))
                #expect(await failure { try await reader.desk.runner.read(order, call) } != nil, "\(text)")
            }
            #expect(try await reader.count(ObjectRef(name: name), filter: .none).value == 2)
            await reader.close()
        }
    }

    @Test func values() async throws {
        let session = try await connect(agent)
        let result = try #require(try await session.execute("""
            SELECT TIMESTAMP '2026-01-02 03:04:05.000006+00', DATE '2026-02-28', DATETIME '2026-02-28 01:02:03', TIME '01:02:03', NUMERIC '1.50', b'\\x00\\xff', JSON '{"a":1}', [1, 2], STRUCT(1 AS a, ['x'] AS b),
            RANGE(TIMESTAMP '2026-01-01', NULL), ST_GEOGPOINT(1, 2), CAST(NULL AS STRING), INTERVAL 1 DAY, 1e308 * 10
            """, options: options).first)
        #expect(result.rows[0].prefix(9) == [.temporal("2026-01-02 03:04:05.000006 UTC"), .temporal("2026-02-28"), .temporal("2026-02-28T01:02:03"), .temporal("01:02:03"), .decimal("1.5"), .bytes(Data([0, 255])),
                                             .json(#"{"a":1}"#), .json("[1, 2]"), .json(#"{"a": 1, "b": ["x"]}"#)])
        await session.close()
    }

    @Test func changesAndRows() async throws {
        try await withTable { session in
            #expect(try await session.execute("UPDATE \(name) SET name = 'c' WHERE id = 1", options: options).first?.affectedRows == 1)
            let rows = try await session.browse(BrowseRequest(object: ObjectRef(name: name))).rows
            #expect(Set(rows) == [[.int(1), .text("c")], [.int(2), .text("b")]])
            let script = try await session.execute("DECLARE x INT64 DEFAULT 5; SELECT x; UPDATE \(name) SET name = 'd' WHERE TRUE; SELECT COUNT(*) FROM \(name)", options: options)
            #expect(script.map(\.commandTag) == ["SELECT 1", "UPDATE 2", "SELECT 1"])
        }
    }

    /// Whether the trial lists the views, and what is behind them.
    @Test func viewsAreSeen() async throws {
        try await withTable { session in
            _ = try await session.execute("CREATE VIEW \(name)_v AS SELECT * FROM \(config.bigQueryDataset ?? "").\(name)", options: options)
            let trial = try await session.desk.runner.tryRunning("SELECT * FROM \(name)_v", location: nil)
            _ = try await session.execute("DROP VIEW \(name)_v", options: options)
            #expect(trial.tables.contains { $0.name == "\(name)_v" } && trial.tables.contains { $0.name == name })
            #expect(trial.statementType == "SELECT" && trial.location != nil)
        }
    }

    @Test func cancelling() async throws {
        let session = try await connect(agent)
        let work = Task { try await session.execute("SELECT COUNT(*) FROM UNNEST(GENERATE_ARRAY(1, 100000)) a, UNNEST(GENERATE_ARRAY(1, 100000)) b, UNNEST(GENERATE_ARRAY(1, 1000)) c WHERE MOD(a * b + c, 7) = 3", options: options) }
        try await Task.sleep(for: .seconds(3))
        await session.cancel()
        #expect(await failure { try await work.value } == .cancelled)
        await session.close()
    }

    @Test func estimates() async throws {
        let session = try await connect(agent)
        let estimate = try await session.estimate("SELECT word FROM `bigquery-public-data.samples.shakespeare`")
        #expect(estimate.kind == .read && estimate.scan != .unknown)
        await session.close()
    }
}

private extension ConnectionConfig {
    var bigQueryProject: BigQueryProject? { if case .bigQuery(let place) = endpoint { place } else { nil } }
    var bigQueryLocation: String? { bigQueryProject?.location }
    var bigQueryDataset: String? { bigQueryProject?.dataset }
}
