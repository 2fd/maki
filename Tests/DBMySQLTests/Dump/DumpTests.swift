import DBCore
import DBLanguage
import Foundation
import System
import Testing
@testable import DBMySQL

private let orders = FakeShop.Table(
    name: "orders", columns: [("id", "int", "auto_increment"), ("total", "decimal(10,2)", ""), ("taxed", "decimal(12,2)", "VIRTUAL GENERATED"), ("note", "text", "")],
    wire: [FakeColumn(name: "id", type: 3, characterSet: 63), FakeColumn(name: "total", type: 246, characterSet: 63, decimals: 2), FakeColumn(name: "note", type: 252)],
    rows: [["1", "10.50", "it's"], ["2", nil, ""]],
    definition: "CREATE TABLE `orders` (\n  `id` int NOT NULL AUTO_INCREMENT,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4 COMMENT='a; b'")
private let report = FakeShop.Table(
    name: "report", type: "VIEW", engine: nil, columns: [("id", "int", ""), ("odd`name", "text", "")],
    definition: "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `report` AS select 1 AS `id`,'x;' AS `odd``name`", collation: "latin1_swedish_ci")
private let trigger = FakeShop.Code(kind: "TRIGGER", name: "stamp", definition: "CREATE DEFINER=`root`@`%` TRIGGER `stamp` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET @a = 1; SET @b = 2; END",
                                    table: "orders")
private let procedure = FakeShop.Code(kind: "PROCEDURE", name: "clean", definition: "CREATE DEFINER=`root`@`%` PROCEDURE `clean`()\nSELECT 1 -- the end",
                                      sqlMode: "ANSI_QUOTES,NO_AUTO_CREATE_USER", collation: "latin1_swedish_ci")
private let event = FakeShop.Code(kind: "EVENT", name: "nightly", definition: "CREATE DEFINER=`root`@`%` EVENT `nightly` ON SCHEDULE EVERY 1 DAY STARTS '2026-01-01 03:00:00' ON COMPLETION NOT PRESERVE ENABLE DO CALL clean()")

/// In the report of each copy of chosen tables.
let onlyTheChosen = "Only the chosen tables, their triggers and the chosen views are in the copy. Other tables, procedures and functions that they use are not."

private let shop = FakeShop(tables: [orders, report], code: [trigger, procedure, event])

@Suite(.timeLimit(.minutes(1))) struct DumpTests {
    @Test func theWholeFile() async throws {
        let copy = try await dump(shop)
        #expect(try copy.file.text == """
            -- MySQL dump made by \(AppIdentity.appName) \(AppIdentity.version)
            --
            -- Database: shop
            -- ------------------------------------------------------
            -- Server version\t8.4.5
            --
            -- Database defaults: CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci
            --
            -- Views, triggers, routines and events keep the account that defined them (DEFINER).

            /*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
            /*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
            /*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
            /*!50503 SET NAMES utf8mb4 */;
            /*!40103 SET @OLD_TIME_ZONE=@@TIME_ZONE */;
            /*!40103 SET TIME_ZONE='+00:00' */;
            /*!40014 SET @OLD_UNIQUE_CHECKS=@@UNIQUE_CHECKS, UNIQUE_CHECKS=0 */;
            /*!40014 SET @OLD_FOREIGN_KEY_CHECKS=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0 */;
            /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
            /*!40111 SET @OLD_SQL_NOTES=@@SQL_NOTES, SQL_NOTES=0 */;

            --
            -- Definition of table `orders`
            --

            CREATE TABLE `orders` (
              `id` int NOT NULL AUTO_INCREMENT,
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB AUTO_INCREMENT=3 DEFAULT CHARSET=utf8mb4 COMMENT='a; b';

            --
            -- Rows of table `orders`
            --

            INSERT INTO `orders` (`id`, `total`, `note`) VALUES
            (1,10.50,'it\\'s'),
            (2,NULL,'');

            --
            -- Stand-ins for the views, because a view can use others
            --

            CREATE VIEW `report` AS SELECT 1 AS `id`, 1 AS `odd``name`;

            --
            -- Definition of trigger `stamp`
            --

            SET SQL_MODE='STRICT_TRANS_TABLES';
            SET COLLATION_CONNECTION=utf8mb4_0900_ai_ci;
            DELIMITER ;;
            CREATE DEFINER=`root`@`%` TRIGGER `stamp` BEFORE INSERT ON `orders` FOR EACH ROW BEGIN SET @a = 1; SET @b = 2; END
            ;;
            DELIMITER ;

            --
            -- Definition of procedure `clean`
            --

            SET SQL_MODE='ANSI_QUOTES';
            SET COLLATION_CONNECTION=latin1_swedish_ci;
            DELIMITER ;;
            CREATE DEFINER=`root`@`%` PROCEDURE `clean`()
            SELECT 1 -- the end
            ;;
            DELIMITER ;

            --
            -- Definition of view `report`
            --

            SET SQL_MODE='NO_AUTO_VALUE_ON_ZERO';
            CREATE OR REPLACE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `report` AS select 1 AS `id`,'x;' AS `odd``name`;

            --
            -- Definition of event `nightly`
            --

            SET SQL_MODE='STRICT_TRANS_TABLES';
            SET COLLATION_CONNECTION=utf8mb4_0900_ai_ci;
            SET TIME_ZONE='SYSTEM';
            DELIMITER ;;
            CREATE DEFINER=`root`@`%` EVENT `nightly` ON SCHEDULE EVERY 1 DAY STARTS '2026-01-01 03:00:00' ON COMPLETION NOT PRESERVE ENABLE DO CALL clean()
            ;;
            DELIMITER ;

            /*!40103 SET TIME_ZONE=@OLD_TIME_ZONE */;
            /*!40101 SET SQL_MODE=@OLD_SQL_MODE */;
            /*!40014 SET FOREIGN_KEY_CHECKS=@OLD_FOREIGN_KEY_CHECKS */;
            /*!40014 SET UNIQUE_CHECKS=@OLD_UNIQUE_CHECKS */;
            /*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
            /*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
            /*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
            /*!40111 SET SQL_NOTES=@OLD_SQL_NOTES */;

            -- Dump completed

            """)
        #expect(copy.report == DumpReport(objects: 5, items: 2, bytes: Int64(try copy.file.content.count)))
    }

    /// The part of the app that shows a file before a restore must have nothing to say about ours.
    @Test func theInspectorKnowsIt() async throws {
        let copy = try await dump(shop)
        let inspection = try await SQLScriptInspector.inspect(try copy.file.reader)
        #expect(inspection.dump == DumpInspection(format: .sql, engine: .mysql, source: "MySQL 8.4.5", database: "shop", objects: ["orders", "report"]))
        #expect(inspection.refusals.isEmpty)
    }

    @Test func progress() async throws {
        let copy = try await dump(shop)
        #expect(copy.progress.last == DumpProgress(completedObjects: 5, totalObjects: 5, bytes: copy.report.bytes))
        #expect(copy.progress.compactMap(\.current) == ["Reading the definitions", "orders", "orders, 2 rows", "report", "stamp", "clean", "report", "nightly"])
        #expect(zip(copy.progress, copy.progress.dropFirst()).allSatisfy { $0.bytes <= $1.bytes && $0.completedObjects <= $1.completedObjects })
    }

    // MARK: Session

    @Test func readsOneInstantWithoutWriting() async throws {
        let server = try await shop.start(), session = try await connect(server, .agent(readOnly: true))
        _ = try await dump(session)
        let statements = server.statements
        let start = try #require(statements.firstIndex(of: "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY"))
        #expect(statements.firstIndex(of: "SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ").map { $0 < start } == true)
        #expect(statements.firstIndex(of: "SET SESSION time_zone = '+00:00'").map { $0 < start } == true)
        #expect(statements.firstIndex(of: "SET SESSION sql_select_limit = 18446744073709551615").map { $0 < start } == true)
        let end = try #require(statements.firstIndex(of: FakeServer.reset))
        #expect(statements[(start + 1)..<end].allSatisfy { sql in ["SELECT ", "SHOW ", "SAVEPOINT ", "ROLLBACK"].contains { sql.hasPrefix($0) } })
        // The server gives each value in full.
        #expect(statements.contains("SELECT `id`, `total`, `note` FROM `orders`"))

        // Nothing of the copy stays in the session, which is as safe as before.
        #expect(server.connections[0].status & 1 == 0)
        #expect(statements[(end + 1)...].contains("SET SESSION TRANSACTION READ ONLY"))
        #expect(statements[(end + 1)...].contains("SET NAMES utf8mb4"))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        #expect(server.connections.count == 1)
    }

    @Test func aServerThatCannotResetLosesTheConnection() async throws {
        let server = try await shop.start(.init(resets: false)), session = try await connect(server)
        _ = try await dump(session)
        #expect(await !session.isAlive)
    }

    @Test func fallsBackWithoutSnapshots() async throws {
        var other = shop
        other.override = { sql, _ in sql.hasPrefix("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY") ? .error(1064, "syntax error") : nil }
        #expect(try await dump(other).report.warnings.isEmpty, "the snapshot is what matters")

        let warning = "The copy is not of one instant: this server cannot give one. Changes that were made meanwhile may be in some tables and not in others."
        other.override = { sql, _ in sql.hasPrefix("START TRANSACTION") ? .error(1064, "syntax error") : nil }
        #expect(try await dump(other).report.warnings == [warning])
        // InnoDB does this when the isolation is another one.
        other.override = { sql, _ in sql.hasPrefix("START TRANSACTION WITH") ? .ok(status: 3, warnings: 1) : nil }
        #expect(try await dump(other).report.warnings == [warning])
        #expect(try await dump(other, DumpRequest(format: .sql, content: .structureOnly)).report.warnings.isEmpty, "definitions have no instant")
    }

    @Test func namesTablesWithoutTransactions() async throws {
        var other = shop
        other.tables += [FakeShop.Table(name: "legacy", engine: "MyISAM"), .init(name: "cache", engine: "MEMORY"), .init(name: "nothing", engine: "BLACKHOLE"), .init(name: "shared", engine: "ndbcluster")]
        #expect(try await dump(other).report.warnings == [
            "Not all the copy is of one instant. These tables have an engine without transactions or snapshots, so they may have later changes than the rest: “legacy (MyISAM)”, “cache (MEMORY)” and “shared (ndbcluster)”.",
        ])
    }

    // MARK: What to copy

    @Test func chosenTables() async throws {
        var other = shop
        other.tables.append(FakeShop.Table(name: "users"))
        other.code.append(FakeShop.Code(kind: "TRIGGER", name: "another", definition: "CREATE TRIGGER `another` BEFORE INSERT ON `users` FOR EACH ROW SET @a = 1", table: "users"))
        let server = try await other.start()
        let objects = [ObjectRef(schema: "shop", name: "orders"), ObjectRef(name: "orders")]
        let copy = try await dump(try await connect(server), DumpRequest(format: .sql, objects: objects))
        let text = try copy.file.text
        #expect(text.contains("TRIGGER `stamp`") && !text.contains("`another`") && !text.contains("`clean`") && !text.contains("`nightly`") && !text.contains("`users`"))
        #expect(copy.report.objects == 2)
        #expect(copy.report.warnings == [onlyTheChosen])
        #expect(!server.statements.contains { $0.contains("ROUTINES") || $0.contains("EVENTS") })
    }

    @Test func wrongChoices() async throws {
        let server = try await shop.start(), session = try await connect(server)
        defer { withExtendedLifetime(server) {} }
        func message(_ objects: [ObjectRef]) async -> String? { await failure { try await dump(session, DumpRequest(format: .sql, objects: objects)) }?.localizedDescription }
        #expect(await message([ObjectRef(name: "orders"), ObjectRef(name: "Orders"), ObjectRef(name: "x")]) == "The database “shop” does not have “Orders” and “x”, or this user cannot see it. (1146)")
        #expect(await message([ObjectRef(schema: "other", name: "orders")])?.contains("Only one database") == true)
        #expect(await message([])?.contains("no table was chosen") == true)
        #expect(await failure { try await dump(session, DumpRequest(format: .postgresCustom)) }?.localizedDescription == "MySQL databases are copied to an SQL file.")
    }

    @Test func needsADatabaseOfTheUser() async throws {
        let server = try await shop.start()
        #expect(await failure { try await dump(try await connect(server, .interactive(readOnly: false), config(server, database: nil))) } == .unsupported("Choose a database first."))
        let system = await failure { try await dump(try await connect(server, .interactive(readOnly: false), config(server, database: "MySQL"))) }
        #expect(system?.localizedDescription.contains("belongs to the server") == true)
        #expect(!server.statements.contains { $0.hasPrefix("START TRANSACTION") })
    }

    @Test func structureOnly() async throws {
        let server = try await shop.start()
        let copy = try await dump(try await connect(server), DumpRequest(format: .sql, content: .structureOnly))
        #expect(copy.report.objects == 5 && copy.report.items == 0)
        #expect(try !copy.file.text.contains("INSERT INTO `orders`"))
        #expect(!server.statements.contains { $0.contains("FROM `orders`") })
    }

    @Test func dataOnly() async throws {
        let copy = try await dump(shop, DumpRequest(format: .sql, content: .dataOnly))
        #expect(copy.report == DumpReport(objects: 1, items: 2, bytes: copy.report.bytes))
        #expect(try !copy.file.text.contains("CREATE "))
        let chosen = try await dump(shop, DumpRequest(format: .sql, objects: [ObjectRef(name: "orders"), ObjectRef(name: "report", kind: .view)], content: .dataOnly))
        #expect(chosen.report.warnings == ["Not in the copy, because a view has no data of its own: “report”."])
    }

    @Test func emptyDatabase() async throws {
        let copy = try await dump(FakeShop())
        #expect(copy.report.objects == 0)
        #expect(copy.report.warnings == ["The copy is empty: there is nothing to copy in the database “shop”."])
        #expect(try copy.file.text.hasSuffix("-- Dump completed\n"))
    }

    // MARK: What cannot be copied as it is

    @Test func rowsOfOtherServers() async throws {
        let server = try await FakeShop(tables: [orders, .init(name: "remote", engine: "FEDERATED")]).start()
        let copy = try await dump(try await connect(server))
        #expect(copy.report.warnings == ["The copy does not have the rows of “remote”: they are in other tables or servers."])
        #expect(!server.statements.contains { $0.hasSuffix("FROM `remote`") })
        #expect(try copy.file.text.contains("CREATE TABLE `remote`"))
    }

    @Test func tablespaces() async throws {
        func table(_ name: String, _ option: String) -> FakeShop.Table { .init(name: name, definition: "CREATE TABLE `\(name)` (`tablespace` int COMMENT 'TABLESPACE x') /*!50100 TABLESPACE \(option) */ ENGINE=InnoDB") }
        let tables = [table("a", "`fast`"), table("b", "`innodb_system`")]
        #expect(try await dump(FakeShop(tables: tables)).report.warnings == ["To restore “a”, the server needs a tablespace with the same name. Tablespaces are not in the copy."])
    }

    @Test func codeOfADatabaseWithAnotherCollation() async throws {
        var other = shop
        other.code[1].databaseCollation = "latin1_swedish_ci"
        #expect(try await dump(other).report.warnings == ["“clean” used another default collation, because the one of the database changed later. Once restored, they use the one of the database."])
    }

    /// The routines of MySQL 9 can import them.
    @Test func libraries() async throws {
        var other = shop
        other.libraries = []
        #expect(try await dump(other).report.warnings.isEmpty)
        other.libraries = ["dates", "text"]
        #expect(try await dump(other).report.warnings == [
            "Not in the copy, because this app does not copy libraries: “dates” and “text”. The procedures and functions that import them cannot be restored without them.",
        ])
        #expect(try await dump(other, DumpRequest(format: .sql, content: .dataOnly)).report.warnings.isEmpty, "it has no routines")
    }

    @Test func brokenViews() async throws {
        var other = shop
        other.tables[1].errors = ["SHOW FIELDS": (1356, "View 'shop.report' references invalid table(s) or column(s)")]
        let copy = try await dump(other)
        #expect(copy.report.warnings == ["Not in the copy, because these views use something that is gone, or the account that defined them is gone or cannot read it: “report”."])
        #expect(try !copy.file.text.contains("VIEW `report`"))
        // The same when the account is gone.
        var orphan = shop
        orphan.tables[1].errors = ["SHOW FIELDS": (1449, "The user specified as a definer ('old'@'%') does not exist")]
        #expect(try await dump(orphan).report.warnings == copy.report.warnings)
        let error = await failure { try await dump(other, DumpRequest(format: .sql, objects: [ObjectRef(name: "report", kind: .view)])) }
        #expect(error?.localizedDescription == "“report” could not be copied. View 'shop.report' references invalid table(s) or column(s) (1356)")
    }

    @Test func mariaDB() async throws {
        let sequence = FakeShop.Table(name: "numbers", type: "SEQUENCE", wire: [FakeShop.integer, FakeShop.integer], rows: [["1001", "0"]],
                                      definition: "CREATE SEQUENCE `numbers` start with 1 minvalue 1 maxvalue 9223372036854775806 increment by 1 cache 1000 nocycle ENGINE=InnoDB")
        var versioned = orders
        versioned.type = "SYSTEM VERSIONED"
        let server = try await FakeShop(tables: [versioned, sequence, .init(name: "new", type: "SOMETHING")]).start(.init(version: "5.5.5-10.11.6-MariaDB"))
        let copy = try await dump(try await connect(server)), statements = try copy.file.statements.map { String(decoding: $0, as: UTF8.self) }
        #expect(copy.report.warnings == [
            "Not in the copy, because this app does not know what they are: “new”.",
            "The copy has the current rows of “orders”, and not the history of changes that MariaDB keeps of them.",
        ])
        // A table can take its default values from the sequence.
        let place = try #require(statements.firstIndex { $0.hasPrefix("CREATE SEQUENCE `numbers`") })
        #expect(statements[place + 1] == "SELECT SETVAL(`numbers`, 1001, 0, 0)")
        #expect(statements[place + 2].hasPrefix("CREATE TABLE `orders`"))
        #expect(server.statements.contains("SET SESSION max_statement_time = 0"))
        #expect(!server.statements.contains("SELECT CURRENT_ROLE()"))
        let inspection = try await SQLScriptInspector.inspect(try copy.file.reader)
        #expect(inspection.dump.source == "MariaDB 10.11.6" && inspection.dump.warnings.isEmpty)
    }
}
