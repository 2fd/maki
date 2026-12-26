import DBCore
import DBLanguage
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private let serverURL = ProcessInfo.processInfo.environment["MAKISQL_TEST_MYSQL_URL"].flatMap { $0.isEmpty ? nil : $0 }

/// Copies tables of the server in `MAKISQL_TEST_MYSQL_URL` and restores them there. Every object has a random name and is dropped at the end.
@Suite("MySQL: dumps with a real server", .enabled(if: serverURL != nil, "Set MAKISQL_TEST_MYSQL_URL to run these tests."), .serialized, .timeLimit(.minutes(2)))
struct RealServerDumpTests {
    private let config: ConnectionConfig
    private let name = "dbq_test_" + String(UInt64.random(in: 0...UInt64.max), radix: 36)
    private let options = ExecuteOptions()

    init() throws { config = try ConnectionStringParser.parse(try #require(serverURL)).config }

    private func connect(_ purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> MySQLSession {
        try await MySQLSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: config.primaryHost?.host ?? "", connectTimeout: .seconds(15))
    }

    /// Creates a table with a trigger and two views that go in the wrong order, runs the body, and drops everything.
    private func withObjects(_ body: (MySQLSession) async throws -> Void) async throws {
        let session = try await connect()
        let outcome: Result<Void, any Error>
        do {
            _ = try await session.execute("""
                SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', time_zone = '-03:00';
                CREATE TABLE `\(name)` (id INT AUTO_INCREMENT PRIMARY KEY, f FLOAT, d DOUBLE, n DECIMAL(65,30), b BIT(10), raw VARBINARY(300), word VARCHAR(50) CHARACTER SET latin1, long_text LONGTEXT,
                day DATE, moment TIMESTAMP(6) NULL, document JSON, place GEOMETRY, twice INT AS (id * 2) STORED, size ENUM('s','it''s'));
                INSERT INTO `\(name)` (id, f, d, n, b, raw, word, long_text, day, moment, document, place, size) VALUES
                (0, 0.1, 0.1, 12345678901234567890.123456789012345678901234567890, b'1000000001', X'00275CFF0A', 'ñandú \\\\ ''x''', '🦆\\n', '0000-00-00', '2026-10-25 01:30:00.000001', '{"a": [1, null]}', ST_GeomFromText('POINT(1 2)'), 'it''s'),
                (7, -3.4028234e38, -1.7976931348623157e308, -1, 0, '', '', REPEAT('x''', 700000), NULL, NULL, NULL, NULL, NULL);
                CREATE VIEW `\(name)_z` AS SELECT id, word FROM `\(name)`;
                CREATE VIEW `\(name)_a` AS SELECT COUNT(*) AS total FROM `\(name)_z`;
                CREATE TRIGGER `\(name)_t` BEFORE INSERT ON `\(name)` FOR EACH ROW BEGIN SET NEW.word = 'changed'; SET @a = ';'; END
                """, options: options)
            outcome = .success(try await body(session))
        } catch {
            outcome = .failure(error)
        }
        let cleaner = try await connect()
        _ = try await cleaner.execute("DROP VIEW IF EXISTS `\(name)_a`, `\(name)_z`; DROP TABLE IF EXISTS `\(name)`", options: options)
        await cleaner.close()
        await session.close()
        try outcome.get()
    }

    private var request: DumpRequest { DumpRequest(format: .sql, objects: [name, "\(name)_a", "\(name)_z"].map { ObjectRef(name: $0) }) }

    @Test func whatComesBackIsTheSame() async throws {
        try await withObjects { session in
            let query = "SELECT t.*, HEX(word), f * 1e0, CRC32(long_text), HEX(place) FROM `\(name)` t ORDER BY id; SELECT * FROM `\(name)_a`"
            let before = try await session.execute(query, options: options).map(\.rows)
            let copy = try await dump(try await connect(.agent(readOnly: true)), request)
            #expect(copy.report.objects == 4 && copy.report.items == 2)
            let inspection = try await SQLScriptInspector.inspect(try copy.file.reader)
            #expect(inspection.refusals.isEmpty && inspection.dump.warnings.isEmpty && Set(inspection.dump.objects) == Set([name, "\(name)_a", "\(name)_z"]))

            // Without permission to replace anything, nothing is lost.
            #expect(await failure { try await restore(copy.file, into: try await connect()) } != nil)
            #expect(try await session.execute(query, options: options).map(\.rows) == before)
            _ = try await session.execute("INSERT INTO `\(name)` (id) VALUES (8)", options: options)
            let report = try await restore(copy.file, into: try await connect(), RestoreOptions(replacesExisting: true))
            #expect(report.items == 2 && report.warnings.isEmpty)
            #expect(try await session.execute(query, options: options).map(\.rows) == before)

            // The trigger is there again, and did not touch the rows of the copy.
            _ = try await session.execute("INSERT INTO `\(name)` (id, word) VALUES (9, 'x')", options: options)
            #expect(try await session.execute("SELECT word FROM `\(name)` WHERE id = 9", options: options).first?.rows == [[.text("changed")]])
        }
    }

    @Test func rowsAloneTakeThePlaceOfTheOnesThatThereAre() async throws {
        try await withObjects { session in
            let copy = try await dump(try await connect(), DumpRequest(format: .sql, objects: [ObjectRef(name: name)], content: .dataOnly))
            _ = try await session.execute("DROP TRIGGER `\(name)_t`; UPDATE `\(name)` SET word = 'y'; INSERT INTO `\(name)` (id) VALUES (8)", options: options)
            #expect(try await restore(copy.file, into: try await connect(), RestoreOptions(replacesExisting: true)).items == 2)
            #expect(try await session.execute("SELECT id, word FROM `\(name)` ORDER BY id", options: options).first?.rows == [[.int(0), .text("ñandú \\ 'x'")], [.int(7), .text("")]])
        }
    }

    /// As `gh-ost` and `pt-online-schema-change` do it: the new table is there before the copy, and gets its rows during it. The manual
    /// does not say whether the lists of the server show the change inside of the transaction.
    @Test func aTableThatTakesThePlaceOfAnotherOne() async throws {
        let session = try await connect(), tables = ["a", "b", "new", "old"].map { "\(name)_\($0)" }
        _ = try await session.execute(tables.prefix(3).map { "CREATE TABLE `\($0)` (id INT PRIMARY KEY); INSERT INTO `\($0)` VALUES (1)" }.joined(separator: "; "), options: options)
        // The time of a table has no fractions.
        _ = try await session.execute("DO SLEEP(1.1); DROP TABLE `\(tables[2])`; CREATE TABLE `\(tables[2])` (id INT PRIMARY KEY)", options: options)
        let isSwapped = Mutex(false), options = options, swap = """
            INSERT INTO `\(tables[2])` VALUES (1), (2), (3);
            RENAME TABLE `\(tables[1])` TO `\(tables[3])`, `\(tables[2])` TO `\(tables[1])`
            """
        let outcome: Result<Dumped, any Error>
        do {
            let file = try ScratchFile(), dumping = try await connect(.agent(readOnly: true))
            let report = try await dumping.dump(DumpRequest(format: .sql, objects: tables.prefix(2).map { ObjectRef(name: $0) }), to: DumpWriter(file.descriptor)) { progress in
                guard progress.current == tables[0], isSwapped.withLock({ isSwapped in defer { isSwapped = true }; return !isSwapped }) else { return }
                // The dump waits here, between its snapshot and the second table.
                let done = DispatchSemaphore(value: 0)
                Task.detached {
                    _ = try? await session.execute(swap, options: options)
                    done.signal()
                }
                done.wait()
            }
            outcome = .success(Dumped(report: report, file: file, progress: []))
        } catch {
            outcome = .failure(error)
        }
        let cleaner = try await connect()
        _ = try await cleaner.execute("DROP TABLE IF EXISTS \(tables.map { "`\($0)`" }.joined(separator: ", "))", options: options)
        await cleaner.close()
        #expect(try outcome.get().report.warnings.contains { $0.contains("replaced, altered or dropped “\(tables[1])”") })
    }

    @Test func wholeDatabase() async throws {
        try await withObjects { session in
            _ = try await session.execute("DELIMITER $$\nCREATE PROCEDURE `\(name)_p`() BEGIN SELECT 1; SELECT 'b;;'; END$$", options: options)
            let copy = try? await dump(try await connect(.agent(readOnly: true)), DumpRequest(format: .sql, content: .structureOnly))
            _ = try await session.execute("DROP PROCEDURE `\(name)_p`", options: options)
            let text = try #require(copy).file.text
            #expect(text.contains("PROCEDURE `\(name)_p`()") && text.contains("TRIGGER `\(name)_t`") && text.hasSuffix("-- Dump completed\n"))
        }
    }
}
