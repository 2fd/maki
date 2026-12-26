import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let serverURL = ProcessInfo.processInfo.environment["MAKISQL_TEST_MYSQL_URL"].flatMap { $0.isEmpty ? nil : $0 }

/// Runs against the server in `MAKISQL_TEST_MYSQL_URL`, which needs a database where the user may create tables and procedures.
/// Every object has a random name and is dropped at the end.
@Suite("MySQL: real server", .enabled(if: serverURL != nil, "Set MAKISQL_TEST_MYSQL_URL to run these tests."), .serialized, .timeLimit(.minutes(1)))
struct RealServerTests {
    private let config: ConnectionConfig
    private let name = "dbq_test_" + String(UInt64.random(in: 0...UInt64.max), radix: 36)
    private let options = ExecuteOptions()

    init() throws { config = try ConnectionStringParser.parse(try #require(serverURL)).config }

    private func connect(_ purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> MySQLSession {
        try await MySQLSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: config.primaryHost?.host ?? "", connectTimeout: .seconds(15))
    }

    /// Creates the table `name`, runs the body and drops the table, whatever happens.
    private func withTable(_ definition: String, _ body: (MySQLSession) async throws -> Void) async throws {
        let session = try await connect()
        _ = try await session.execute("CREATE TABLE `\(name)` (\(definition))", options: options)
        let outcome: Result<Void, any Error>
        do { outcome = .success(try await body(session)) } catch { outcome = .failure(error) }
        let cleaner = try await connect()
        _ = try await cleaner.execute("DROP TABLE IF EXISTS `\(name)`", options: options)
        await cleaner.close()
        await session.close()
        try outcome.get()
    }

    private var table: ObjectRef { ObjectRef(name: name) }

    @Test func connects() async throws {
        let session = try await connect()
        #expect(await !session.serverInfo.version.isEmpty)
        #expect(await session.isAlive)
        try await session.ping()
        let row = try #require(try await session.execute("SELECT DATABASE(), @@character_set_results, CONNECTION_ID()", options: options).first?.rows.first)
        #expect(await row[0].text == session.currentDatabase)
        #expect(row[1].text == "utf8mb4")
        if let database = await session.currentDatabase { #expect(try await session.listDatabases().contains(database)) }
        await session.close()
        #expect(await !session.isAlive)
    }

    @Test func wrongPassword() async throws {
        var wrong = config
        wrong.password = "wrong \(name)"
        let error = await failure {
            try await MySQLSession.connect(config: wrong, purpose: .interactive(readOnly: false), endpoint: try #require(wrong.primaryHost), tlsServerName: wrong.primaryHost?.host ?? "", connectTimeout: .seconds(15))
        }
        guard case .authentication(let message) = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(!message.contains(name))
    }

    @Test func types() async throws {
        let definition = """
            id BIGINT UNSIGNED PRIMARY KEY, tiny TINYINT(1), whole INT, padded INT(6) UNSIGNED ZEROFILL, exact DECIMAL(20,5), approximate DOUBLE, bits BIT(10), word VARCHAR(50),
            long_text MEDIUMTEXT, raw VARBINARY(20), picture BLOB, day DATE, moment DATETIME(6), clock TIME, period YEAR, size ENUM('s','it''s'), tags SET('a','b'), document JSON
            """
        try await withTable(definition) { session in
            _ = try await session.execute("""
                INSERT INTO `\(name)` VALUES (18446744073709551615, 2, -5, 42, 123456789012345.67890, 0.1, b'1000000101', 'ñandú 🦆 \\\\ ''x''', 'long', X'00FF', X'', '2026-02-28',
                '2026-01-02 03:04:05.000006', '-838:59:59', 2026, 'it''s', 'a,b', '{"a": [1, null]}'), (1, \(Array(repeating: "NULL", count: 17).joined(separator: ", ")))
                """, options: options)
            let result = try #require(try await session.execute("SELECT * FROM `\(name)` ORDER BY id DESC", options: options).first)
            let isMariaDB = await session.serverInfo.product == "MariaDB"
            #expect(result.rows[0] == [
                .uint(.max), .int(2), .int(-5), .decimal("000042"), .decimal("123456789012345.67890"), .decimal("0.1"), .text("1000000101"), .text("ñandú 🦆 \\ 'x'"),
                .text("long"), .bytes(Data([0, 255])), .bytes(Data()), .temporal("2026-02-28"), .temporal("2026-01-02 03:04:05.000006"), .temporal("-838:59:59"),
                .decimal("2026"), .text("it's"), .text("a,b"), isMariaDB ? .text(#"{"a": [1, null]}"#) : .json(#"{"a": [1, null]}"#),
            ])
            #expect(result.rows[1].dropFirst().allSatisfy { $0.isNull })
            #expect(result.columns[0].typeName == "bigint unsigned")
            #expect(result.columns[7].typeName == "varchar(50)")
            #expect(result.columns[15].kind == .enumeration)

            // What is read describes the same values when it is written back.
            let structure = try await session.describe(table)
            #expect(structure.columns[15].enumValues == ["s", "it's"])
            #expect(structure.ddl?.contains(name) == true)
            let copy = Dictionary(uniqueKeysWithValues: zip(structure.columns.map(\.name), result.rows[0])).merging(["id": .int(7)]) { $1 }
            try await session.apply(ChangeSet(object: table, columns: structure.columns, changes: [.insert(values: copy)]))
            let written = try #require(try await session.execute("SELECT * FROM `\(name)` WHERE id = 7", options: options).first?.rows.first)
            #expect(Array(written.dropFirst()) == Array(result.rows[0].dropFirst()))
        }
    }

    @Test func browseAndEdit() async throws {
        try await withTable("id INT AUTO_INCREMENT PRIMARY KEY, label VARCHAR(20) NOT NULL, KEY by_label (label)") { session in
            _ = try await session.execute("INSERT INTO `\(name)` (label) VALUES ('a'), ('b'), ('c'), ('b')", options: options)
            #expect(try await session.listObjects(schema: nil).contains { $0.ref == table })
            let filter = RowFilter.conditions([FilterCondition(column: "label", value: "b")], matchAll: true)
            let page = try await session.browse(BrowseRequest(object: table, filter: filter, sort: [SortOrder(column: "label")], limit: 10))
            #expect(page.rows.map { $0[0] } == [.int(2), .int(4)])
            #expect(try await session.count(table, filter: filter).value == 2)
            #expect(try await session.count(table, filter: .none).value == 4)

            let structure = try await session.describe(table)
            #expect(structure.identityColumns == ["id"])
            #expect(structure.columns[0].isGenerated)
            #expect(structure.indexes.map(\.name) == ["PRIMARY", "by_label"])
            func changes(_ list: RowChange...) -> ChangeSet { ChangeSet(object: table, columns: structure.columns, changes: list) }
            // The same value again still counts as one row.
            try await session.apply(changes(.update(identity: ["id": .int(1)], values: ["label": .text("a")]), .delete(identity: ["id": .int(4)]), .insert(values: ["label": .text("d")])))
            guard case .conflict = await failure({ try await session.apply(changes(.delete(identity: ["id": .int(1)]), .delete(identity: ["id": .int(999)]))) }) else { Issue.record("no conflict"); return }
            #expect(try await session.execute("SELECT label FROM `\(name)` ORDER BY id", options: options).first?.rows == [[.text("a")], [.text("b")], [.text("c")], [.text("d")]])
        }
    }

    /// Without strict mode, the server would store 999.99, `?` and the first three letters.
    @Test func savesOnlyWhatFits() async throws {
        try await withTable("id INT PRIMARY KEY, price DECIMAL(5,2), old VARCHAR(20) CHARACTER SET latin1, short VARCHAR(3)") { session in
            _ = try await session.execute("INSERT INTO `\(name)` VALUES (1, 1.5, 'a', 'b'); SET SESSION sql_mode = ''", options: options)
            let structure = try await session.describe(table)
            for (column, value) in [("price", DBValue.decimal("123456")), ("old", .text("🦆")), ("short", .text("four"))] {
                let changes = ChangeSet(object: table, columns: structure.columns, changes: [.update(identity: ["id": .int(1)], values: [column: value])])
                guard case .server = await failure({ try await session.apply(changes) }) else { Issue.record("\(column) was saved"); return }
            }
            #expect(try await session.execute("SELECT price, old, short, @@sql_mode FROM `\(name)`", options: options).first?.rows == [[.decimal("1.50"), .text("a"), .text("b"), .text("")]])
        }
    }

    @Test func errorsAndWarnings() async throws {
        let session = try await connect()
        let text = "SELECT 1;\nSELECT 'ñ'\nFORM nowhere"
        guard case .server(let error) = await failure({ try await session.execute(text, options: options) }) else { Issue.record("no error"); return }
        #expect(error.code == "1064")
        #expect(error.position.map { String(decoding: Array(text.utf16)[$0...], as: UTF16.self) }?.contains("nowhere") == true)
        let warned = try await session.execute("SELECT CAST('1a' AS SIGNED)", options: options)
        #expect(warned.first?.notices.contains { $0.contains("1292") } == true)
        await session.close()
    }

    private static let huge = "SELECT a.column_name FROM information_schema.columns a, information_schema.columns b, information_schema.columns c, information_schema.columns d"

    @Test func rowLimitLeavesTheSessionUsable() async throws {
        let session = try await connect()
        let result = try #require(try await session.execute(Self.huge, options: ExecuteOptions(rowLimit: 1000)).first)
        #expect(result.rows.count == 1000)
        #expect(result.isTruncated)
        #expect(try await session.execute("SELECT 1", options: options).first?.rows == [[.int(1)]])
        await session.close()
    }

    @Test func cancelAndTimeout() async throws {
        let session = try await connect()
        let task = Task { try await session.execute(Self.huge + " WHERE a.column_name = 'x' AND SLEEP(0.01) = 5", options: ExecuteOptions()) }
        try await Task.sleep(for: .milliseconds(500))
        await session.cancel()
        #expect(await failure { try await task.value } == .cancelled)
        guard case .timeout = await failure({ try await session.execute("SELECT SLEEP(20)", options: ExecuteOptions(timeout: .milliseconds(300))) }) else { Issue.record("no timeout"); return }
        #expect(try await session.execute("SELECT 1", options: options).first?.rows == [[.int(1)]])
        await session.close()
    }

    @Test func readOnly() async throws {
        try await withTable("id INT PRIMARY KEY") { writer in
            _ = try await writer.execute("INSERT INTO `\(name)` VALUES (1)", options: options)
            let session = try await connect(.agent(readOnly: true))
            #expect(try await session.execute("SELECT id FROM `\(name)`", options: options).first?.rows == [[.int(1)]])
            guard case .unsupported = await failure({ try await session.execute("DELETE FROM `\(name)`", options: options) }) else { Issue.record("it ran"); return }
            // These pass the first check of the driver, so it is the server that refuses.
            guard case .server(let error) = await failure({ try await session.execute("WITH a AS (SELECT 1 AS id) DELETE FROM `\(name)` WHERE id IN (SELECT id FROM a)", options: options) }) else {
                Issue.record("it ran")
                return
            }
            #expect(["1792", "1064"].contains(error.code)) // MariaDB has no DELETE after WITH
            guard case .server(let direct) = await failure({ try await session.send("DELETE FROM `\(name)`", .user(isRead: false)) }) else { Issue.record("the session allows writes"); return }
            #expect(direct.code == "1792")
            #expect(try await writer.execute("SELECT COUNT(*) FROM `\(name)`", options: options).first?.rows == [[.int(1)]])
            await session.close()
        }
    }

    @Test func proceduresReturnSeveralResults() async throws {
        let session = try await connect()
        _ = try await session.execute("DELIMITER $$\nCREATE PROCEDURE `\(name)`() BEGIN SELECT 1; SELECT 'b', 2; END$$", options: options)
        let results = try? await session.execute("CALL `\(name)`()", options: options)
        _ = try await session.execute("DROP PROCEDURE `\(name)`", options: options)
        #expect(results?.map(\.rows) == [[[.int(1)]], [[.text("b"), .int(2)]]])
        await session.close()
    }

    @Test func reconnectsAfterBeingKilled() async throws {
        let session = try await connect(), other = try await connect()
        let id = try #require(try await session.execute("SELECT CONNECTION_ID()", options: options).first?.rows.first?.first?.text)
        _ = try await other.execute("KILL \(id)", options: options)
        while await session.isAlive { try await Task.sleep(for: .milliseconds(20)) }
        let result = try #require(try await session.execute("SELECT 1", options: options).first)
        #expect(result.rows == [[.int(1)]])
        #expect(result.notices.contains { $0.contains("Connected again") })
        await session.close()
        await other.close()
    }
}
