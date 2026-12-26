import DBCore
import Foundation
import Testing
@testable import DBRemoteSQLite

private func variable(_ name: String) -> String? { ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 } }
private let d1URL = variable("MAKISQL_TEST_D1_URL"), tursoURL = variable("MAKISQL_TEST_TURSO_URL")
private let d1Reader = variable("MAKISQL_TEST_D1_READ_TOKEN"), tursoReader = variable("MAKISQL_TEST_TURSO_READ_TOKEN")

/// Against the real services, with everything that their documentation does not say, or that only a third party tried.
///
/// - `MAKISQL_TEST_D1_URL`: `d1://<account>/<database>?token=…`, with D1 Edit. `MAKISQL_TEST_D1_READ_TOKEN`: with only D1 Read.
/// - `MAKISQL_TEST_TURSO_URL`: `libsql://…?authToken=…`. `MAKISQL_TEST_TURSO_READ_TOKEN`: made with `--read-only`.
///
/// Use an empty database: the restore stops it for a moment. Every table has a random name and is dropped at the end.
@Suite("D1 and Turso: real servers", .serialized, .timeLimit(.minutes(3))) struct RealServerTests {
    enum Service: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case d1, turso
        var testDescription: String { rawValue }
        var url: String? { self == .d1 ? d1URL : tursoURL }
        var reader: String? { self == .d1 ? d1Reader : tursoReader }
        static let available = allCases.filter { $0.url != nil }
        static let withReader = available.filter { $0.reader != nil }
    }

    private let name = "dbq_test_" + String(UInt64.random(in: 0...UInt64.max), radix: 36)

    private func connect(_ service: Service, _ purpose: SessionPurpose = .interactive(readOnly: false), token: String? = nil) async throws -> any DatabaseSession {
        var config = try ConnectionStringParser.parse(try #require(service.url)).config
        if let token { config.password = token }
        return try await (service == .d1 ? D1Driver.connect : LibSQLDriver.connect)(config, purpose, .seconds(30))
    }

    private func withTable(_ service: Service, _ definition: String, _ body: (any DatabaseSession) async throws -> Void) async throws {
        let session = try await connect(service)
        _ = try await session.one("CREATE TABLE \(name) (\(definition))")
        let outcome: Result<Void, any Error>
        do { outcome = .success(try await body(session)) } catch { outcome = .failure(error) }
        _ = try await connect(service).one("DROP TABLE IF EXISTS \(name)")
        await session.close()
        try outcome.get()
    }

    @Test(.enabled(if: !Service.available.isEmpty, "Set MAKISQL_TEST_D1_URL or MAKISQL_TEST_TURSO_URL to run it."), arguments: Service.available)
    func valuesAreExact(_ service: Service) async throws {
        try await withTable(service, "id INTEGER PRIMARY KEY, a, b REAL, c BLOB, d TEXT") { session in
            _ = try await session.one("INSERT INTO \(name) VALUES (9223372036854775807, '9007199254740993', 1, X'00ff', 'é;--'), (9007199254740993, 5, -9e999, NULL, CAST(X'610062' AS TEXT))")
            let result = try await session.browse(BrowseRequest(object: ObjectRef(name: name), sort: [SortOrder(column: "id")]))
            #expect(result.rows[0].prefix(2) == [.int(9_007_199_254_740_993), .int(5)] && result.rows[0][4] == .text("a\0b"))
            #expect(result.rows[1] == [.int(.max), .text("9007199254740993"), .double(1), .bytes(Data([0, 255])), .text("é;--")])
            if service == .d1 { #expect(result.rows[0][2] == .double(-.infinity) && result.rowsRead != nil) }
            #expect(try await session.listObjects(schema: nil).contains { $0.ref.name == name })
        }
    }

    /// Checks 9 and 16 of the research: `changes()` in a group, and that a group is undone whole.
    @Test(.enabled(if: !Service.available.isEmpty), arguments: Service.available)
    func aSaveIsWholeOrNothing(_ service: Service) async throws {
        try await withTable(service, "id INTEGER PRIMARY KEY, a TEXT") { session in
            _ = try await session.one("INSERT INTO \(name) VALUES (1, 'x'), (2, 'y')")
            let table = ObjectRef(name: name), columns = try await session.describe(table).columns
            let good = RowChange.update(identity: ["id": .int(1)], values: ["a": .text("changed; --")])
            guard case .conflict = await failure({ try await session.apply(ChangeSet(object: table, columns: columns, changes: [good, .delete(identity: ["id": .int(9)])])) }) else { Issue.record("no conflict"); return }
            #expect(try await session.one("SELECT a FROM \(name) ORDER BY id").rows == [[.text("x")], [.text("y")]])
            try await session.apply(ChangeSet(object: table, columns: columns, changes: [good, .delete(identity: ["id": .int(2)])]))
            #expect(try await session.one("SELECT a FROM \(name) ORDER BY id").rows == [[.text("changed; --")]])
        }
    }

    /// Whether a pure read ever reports a change is not documented for D1.
    @Test(.enabled(if: !Service.available.isEmpty), arguments: Service.available)
    func aReadOnlySessionReads(_ service: Service) async throws {
        let session = try await connect(service, .agent(readOnly: true))
        #expect(try await session.one("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100) SELECT i FROM n ORDER BY -i", rowLimit: 3).rows == [[.int(100)], [.int(99)], [.int(98)]])
        guard case .server(let error) = await failure({ _ = try await session.one("SELECT 1 FRM x y") }) else { Issue.record("no error"); return }
        #expect(error.position != nil)
        #expect(await !session.readOnlyGuarantee.isByServer)
    }

    @Test(.enabled(if: !Service.withReader.isEmpty, "Set MAKISQL_TEST_D1_READ_TOKEN or MAKISQL_TEST_TURSO_READ_TOKEN too."), arguments: Service.withReader)
    func aTokenThatReadsCannotWrite(_ service: Service) async throws {
        let session = try await connect(service, .agent(readOnly: true), token: service.reader), guarantee = await session.readOnlyGuarantee
        // Turso Cloud is not `sqld`, and nothing there proves it.
        if service == .d1 { #expect(guarantee.isByServer) }
        let writer = try await connect(service, token: service.reader)
        #expect(await failure { _ = try await writer.one("CREATE TABLE \(name) (a)") } != nil)
        #expect(try await session.listObjects(schema: nil).allSatisfy { $0.ref.name != name })
    }

    @Test(.enabled(if: !Service.available.isEmpty), arguments: Service.available)
    func aCopyComesBack(_ service: Service) async throws {
        try await withTable(service, "id INTEGER PRIMARY KEY, a, b") { session in
            _ = try await session.one("INSERT INTO \(name) VALUES (1, 'it''s; --', X'00ff'), (9007199254740993, 1.0, NULL), (3, '\(String(repeating: "long ", count: 15_000))', '\(String(repeating: "y", count: 20_000))')")
            let file = try DumpFixture(), before = try await session.browse(BrowseRequest(object: ObjectRef(name: name))).rows
            #expect(try await file.dump(session, objects: [name]).items == 3)
            _ = try await session.one("DELETE FROM \(name) WHERE id = 1")
            _ = try await file.restore(session, replacing: true)
            #expect(try await session.browse(BrowseRequest(object: ObjectRef(name: name))).rows == before)
        }
    }
}
