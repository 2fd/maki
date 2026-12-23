import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private let dropTable = "DROP TABLE IF EXISTS ", dropView = "DROP VIEW IF EXISTS "
private let withoutKeys = "SET @dump_key_checks = @@foreign_key_checks, foreign_key_checks = 0", withKeys = "SET foreign_key_checks = @dump_key_checks"
private let replacing = RestoreOptions(replacesExisting: true)

@Suite(.timeLimit(.minutes(1))) struct ReplacingTests {
    /// Each table once: the stand-in of a view, and the rows that came before, must stay.
    @Test func makesRoomForWhatTheFileHas() async throws {
        let server = try await restoreTarget()
        let text = """
            CREATE TABLE `a` (id int);
            LOCK TABLES `a` WRITE;
            INSERT INTO `a` VALUES (1);
            INSERT INTO shop.a VALUES (2);
            CREATE VIEW `v` AS SELECT 1 AS `id`;
            CREATE OR REPLACE VIEW `v` AS SELECT 2 AS `id`;
            CREATE TEMPORARY TABLE `t` (id int);
            DELIMITER ;;
            CREATE DEFINER=root@localhost TRIGGER `stamp` BEFORE INSERT ON `a` FOR EACH ROW SET @a = 1;;
            CREATE PROCEDURE `p`() SELECT 1;;
            CREATE FUNCTION f() RETURNS int RETURN 1;;
            CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1;;
            DELIMITER ;

            """
        let report = try await restore(text, on: server, replacing)
        #expect(server.restored == [
            withoutKeys, dropTable + "`a`", dropView + "`a`", withKeys, "CREATE TABLE `a` (id int)", "LOCK TABLES `a` WRITE", "INSERT INTO `a` VALUES (1)", "INSERT INTO shop.a VALUES (2)",
            withoutKeys, dropTable + "`v`", dropView + "`v`", withKeys, "CREATE VIEW `v` AS SELECT 1 AS `id`", "CREATE OR REPLACE VIEW `v` AS SELECT 2 AS `id`", "CREATE TEMPORARY TABLE `t` (id int)",
            withoutKeys, "DROP TRIGGER IF EXISTS `stamp`", withKeys, "CREATE  TRIGGER `stamp` BEFORE INSERT ON `a` FOR EACH ROW SET @a = 1",
            withoutKeys, "DROP PROCEDURE IF EXISTS `p`", withKeys, "CREATE PROCEDURE `p`() SELECT 1",
            withoutKeys, "DROP FUNCTION IF EXISTS f", withKeys, "CREATE FUNCTION f() RETURNS int RETURN 1",
            withoutKeys, "DROP EVENT IF EXISTS `e`", withKeys, "CREATE EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT 1",
        ])
        #expect(report.items == 2 && report.objects == 7)
    }

    /// A file with rows alone takes the place of the rows that there are.
    @Test func replacesTheRows() async throws {
        let server = try await restoreTarget()
        _ = try await restore("LOCK TABLES `a` WRITE;\nINSERT INTO `a` VALUES (1);\nINSERT INTO `a` VALUES (2);\nUNLOCK TABLES;\nREPLACE INTO b VALUES (1);\n", on: server, replacing)
        #expect(server.restored == [
            withoutKeys, "TRUNCATE TABLE `a`", withKeys, "LOCK TABLES `a` WRITE", "INSERT INTO `a` VALUES (1)", "INSERT INTO `a` VALUES (2)", "UNLOCK TABLES",
            withoutKeys, "TRUNCATE TABLE b", withKeys, "REPLACE INTO b VALUES (1)",
        ])
    }

    @Test func mariaDB() async throws {
        let server = try await restoreTarget(.init(version: "11.4.2-MariaDB"))
        // The first line is the one that turns off the commands of its client.
        let report = try await restore("/*M!999999\\- enable the sandbox mode */ \nCREATE SEQUENCE `s` start with 1;\nSELECT SETVAL(`s`, 5, 0, 0);\n", on: server, replacing)
        #expect(server.restored == [withoutKeys, dropTable + "`s`", dropView + "`s`", withKeys, "/*M!999999\\- enable the sandbox mode */ \nCREATE SEQUENCE `s` start with 1", "SELECT SETVAL(`s`, 5, 0, 0)"])
        #expect(server.statements.contains("SET SESSION max_statement_time = 0"))
        #expect(report.objects == 1)
    }

    @Test func leavesWhatIsThereWithoutTheOption() async throws {
        let server = try await restoreTarget { sql, _ in sql.hasPrefix("CREATE TABLE") ? .error(1050, "Table 'a' already exists") : nil }
        let error = await failure { try await restore("CREATE TABLE a (id int);\n", on: server) }
        #expect(error?.localizedDescription == "Table 'a' already exists. It stopped at line 1, CREATE TABLE a. Nothing was changed before it. (1050)")
        #expect(server.restored == ["CREATE TABLE a (id int)"])
    }

    @Test func failsWhileMakingRoom() async throws {
        let server = try await restoreTarget { sql, _ in sql.hasPrefix("DROP TABLE") ? .error(1142, "DROP command denied") : nil }
        let error = await failure { try await restore("SET NAMES utf8mb4;\nCREATE TABLE a (id int);\n", on: server, replacing) }
        #expect(error?.localizedDescription == "DROP command denied. It stopped at line 2, CREATE TABLE a. Nothing was changed before it. What it replaces may be gone already. (1142)")
    }
}

@Suite(.timeLimit(.minutes(1))) struct RestoreFailureTests {
    private static let text = "SET NAMES utf8mb4;\nCREATE TABLE a (id int);\nINSERT INTO a VALUES (1);\n\nINSERT INTO a\nVALUES ('secret');\nCREATE TABLE b (id int);\n"

    @Test func saysWhereItStopped() async throws {
        let server = try await restoreTarget { sql, _ in sql.contains("secret") ? .error(1366, "Incorrect integer value") : nil }
        let session = try await connect(server)
        let error = await failure { try await restore(try ScratchFile(Self.text), into: session) }
        #expect(error?.localizedDescription == "Incorrect integer value. It stopped at line 5, INSERT INTO a. Before it, 3 statements had run, and MySQL cannot undo that. (1366)")
        #expect(server.restored.last?.contains("secret") == true, "nothing runs after it")
        #expect(server.statements.contains(FakeServer.reset))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }

    @Test func nothingChangedYet() async throws {
        let server = try await restoreTarget { sql, _ in sql.hasPrefix("SET GLOBAL") ? .error(1227, "Access denied") : nil }
        let error = await failure { try await restore("SET NAMES utf8mb4;\nSET GLOBAL x = 1;\n", on: server) }
        #expect(error?.localizedDescription.contains("Nothing was changed before it.") == true)
    }

    @Test func accountsOfOtherServers() async throws {
        let server = try await restoreTarget { sql, _ in sql.contains("DEFINER") ? .error(1227, "Access denied; you need SET_USER_ID") : nil }
        let error = await failure { try await restore("CREATE DEFINER=a@b VIEW v AS SELECT 1;\n", on: server, RestoreOptions(skipsOwnership: false)) }
        #expect(error?.localizedDescription.contains("It stopped at line 1, CREATE VIEW v. To restore it with this user, do not restore the owners.") == true)
    }

    @Test func rowsThatTheServerUndoes() async throws {
        let server = try await restoreTarget { sql, _ in sql.contains("bad") ? .error(1062, "Duplicate entry") : nil }
        let inserted = await failure { try await restore("CREATE TABLE a (id int);\nSTART TRANSACTION;\nINSERT INTO a VALUES (1);\nINSERT INTO a VALUES (bad);\n", on: server) }
        #expect(inserted?.localizedDescription.contains("cannot undo that. Only what came after the last COMMIT is undone.") == true)
        // This one commits before it fails.
        let created = await failure { try await restore("START TRANSACTION;\nINSERT INTO a VALUES (1);\nCREATE TABLE bad (id int);\n", on: server) }
        #expect(created?.localizedDescription.contains("COMMIT") == false)
        let report = try await restore("START TRANSACTION;\nINSERT INTO a VALUES (1);\n", on: server)
        #expect(report.warnings == ["The file does not commit its last transaction, so the server undid what came after the last COMMIT."])
    }

    @Test func theConnectionIsLost() async throws {
        let server = try await restoreTarget { sql, peer in
            guard sql.contains("secret") else { return nil }
            return .custom { $0.close() }
        }
        let session = try await connect(server)
        guard case .outcomeUnknown(let message) = await failure({ try await restore(try ScratchFile(Self.text), into: session) }) else { Issue.record("no error"); return }
        #expect(message.hasSuffix("It stopped at line 5, INSERT INTO a. Before it, 3 statements had run, and MySQL cannot undo that."))
        #expect(await !session.isAlive)
        #expect(server.connections.count == 1, "it does not go on in another connection, without the settings of the file")
    }

    @Test func cancelling() async throws {
        let server = try await restoreTarget { sql, _ in
            guard sql.contains("secret") else { return nil }
            return .custom { peer in
                try await peer.waitForKill()
                try await peer.answer(.error(1317, "Query execution was interrupted", state: "70100"))
            }
        }
        let session = try await connect(server), file = try ScratchFile(Self.text)
        let work = Task { try await restore(file, into: session) }
        while !server.statements.contains(where: { $0.contains("secret") }) { try await Task.sleep(for: .milliseconds(2)) }
        work.cancel()
        #expect(await failure { try await work.value } == .cancelled)
        #expect(!server.statements.contains { $0.contains("CREATE TABLE b") })
        #expect(server.statements.contains("KILL QUERY 1") && server.statements.contains(FakeServer.reset))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }

    /// The file is read for minutes before its first statement goes out.
    @Test func theConnectionDoesNotLookIdleWhileTheFileIsChecked() async throws {
        let server = try await restoreTarget()
        var tuning = MySQLSession.Tuning.fast
        tuning.idleLimit = .zero
        let comment = "-- " + String(repeating: "x", count: 1 << 20) + "\nSELECT 1;\n"
        try await restore(try ScratchFile(String(repeating: comment, count: 5)), into: try await connect(server, tuning: tuning))
        #expect(server.statements.contains("DO 0"))
    }

    @Test func numbersWithoutSense() async throws {
        let server = try await restoreTarget { sql, _ in sql.hasPrefix("INSERT") ? .ok(affected: .max) : nil }
        #expect(try await restore(String(repeating: "INSERT INTO a VALUES (1);\n", count: 3), on: server).items == .max - 1)
    }

    // MARK: Warnings

    @Test func valuesThatTheServerChanged() async throws {
        let server = try await restoreTarget { sql, _ in
            if sql.hasPrefix("SHOW WARNINGS") {
                return .rows(FakeShop.text("Level", "Code", "Message"), [["Note", "1051", "Unknown table"], ["Warning", "1681", "Integer display width is deprecated"], ["Warning", "1265", "Data truncated for column 'x' at row 1"]])
            }
            return sql.hasPrefix("INSERT") ? .ok(affected: 1, warnings: 2) : nil
        }
        let report = try await restore("CREATE TABLE a (id int);\nINSERT INTO a VALUES (1);\n", on: server)
        #expect(report.warnings == ["Line 2, INSERT INTO a: Data truncated for column 'x' at row 1 (1265)"])
    }

    private func warnings(of text: String, _ rows: [[FakeValue]], count: UInt16 = 1) async throws -> [String] {
        let server = try await restoreTarget { sql, _ in
            if sql.hasPrefix("SHOW WARNINGS") { return .rows(FakeShop.text("Level", "Code", "Message"), rows) }
            return sql.hasPrefix("SET") || sql.hasPrefix("SELECT") ? nil : .ok(affected: 1, warnings: count)
        }
        return try await restore(text, on: server).warnings
    }

    /// Without strict modes, a server that cannot do what a definition says does something else.
    @Test(arguments: ["CREATE TABLE", "ALTER TABLE"]) func definitionsThatTheServerChanged(verb: String) async throws {
        let short: [FakeValue] = ["Warning", "1071", "Specified key was too long; max key length is 767 bytes"]
        let format: [[FakeValue]] = [["Warning", "1478", "InnoDB: ROW_FORMAT=COMPRESSED is ignored."], ["Warning", "1478", "InnoDB: assuming ROW_FORMAT=DYNAMIC."]]
        #expect(try await warnings(of: "\(verb) a (x int);\n", [short] + format + [short, short, ["Note", "1051", "Unknown table"]]) == [
            "Line 1, \(verb) a: Specified key was too long; max key length is 767 bytes (1071), and 2 more like it",
            "Line 1, \(verb) a: InnoDB: ROW_FORMAT=COMPRESSED is ignored. (1478)",
            "Line 1, \(verb) a: InnoDB: assuming ROW_FORMAT=DYNAMIC. (1478)",
        ])
    }

    @Test func warningsThatDoNotMatter() async throws {
        let noise = ["1031", "1287", "1681", "1831", "3719", "3778"].map { ["Warning", FakeValue.text($0), "It is deprecated"] as [FakeValue] }
        #expect(try await warnings(of: "CREATE TABLE a (id int(11));\nINSERT INTO a VALUES (1);\n", noise + [["Note", "1246", "Converting column"]]).isEmpty)
    }

    /// A code that nobody expected is not lost, and one that comes in each row is told once.
    @Test func warningsOfRows() async throws {
        let rows = (1...3).map { ["Warning", "1062", .text("Duplicate entry '\($0)' for key 'PRIMARY'")] as [FakeValue] }
        #expect(try await warnings(of: "INSERT IGNORE INTO a VALUES (1);\n", rows) == ["Line 1, INSERT INTO a: Duplicate entry '1' for key 'PRIMARY' (1062), and 2 more like it"])
        let many = [[FakeValue]](repeating: ["Warning", "1265", "Data truncated"], count: 64)
        #expect(try await warnings(of: "INSERT INTO a VALUES (1);\n", many, count: 900) == ["Line 1, INSERT INTO a: Data truncated (1265), and at least 63 more like it"])
        #expect(try await warnings(of: "INSERT INTO a VALUES (1);\n", []) == ["1 more statement ended with warnings that were not read."])
        #expect(try await warnings(of: "INSERT INTO a VALUES (1);\n", [["Warning", "\u{1B}[2J", "a\nb"]]) == ["Line 1, INSERT INTO a: a\u{FFFD}b (\u{FFFD}[2J)"])
    }

    @Test func definitionsAfterManyWarnings() async throws {
        let server = try await restoreTarget { sql, _ in
            if sql.hasPrefix("SHOW WARNINGS") { return .rows(FakeShop.text("Level", "Code", "Message"), [["Warning", "1287", "It is deprecated"]]) }
            return sql.hasPrefix("INSERT") || sql.hasPrefix("ALTER") ? .ok(warnings: 1) : nil
        }
        let report = try await restore(String(repeating: "INSERT INTO a VALUES (1);\n", count: 201) + "ALTER TABLE a ADD KEY (x);\n", on: server)
        #expect(report.warnings == ["1 more statement ended with warnings that were not read."])
        #expect(server.restored.suffix(2) == ["ALTER TABLE a ADD KEY (x)", "SHOW WARNINGS LIMIT 64"])
    }

    @Test func manyWarnings() async throws {
        let server = try await restoreTarget { sql, _ in
            if sql.hasPrefix("SHOW WARNINGS") { return .rows(FakeShop.text("Level", "Code", "Message"), [["Warning", "1265", "Data truncated"]]) }
            return sql.hasPrefix("INSERT") ? .ok(affected: 1, warnings: 1) : nil
        }
        let report = try await restore(String(repeating: "INSERT INTO a VALUES (1);\n", count: 250), on: server)
        #expect(report.warnings.count == 101)
        #expect(report.warnings.last == "There are 101 more problems like these.")
        #expect(server.statements.filter { $0.hasPrefix("SHOW WARNINGS") }.count == 200)
    }
}
