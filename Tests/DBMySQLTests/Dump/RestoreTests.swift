import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMySQL

/// What a server answers during a restore.
func restoreTarget(_ options: FakeServer.Options = .init(), ignoresCase: Bool = false, collation: String = "utf8mb4_0900_ai_ci",
                    _ respond: @escaping FakeServer.Respond = { _, _ in nil }) async throws -> FakeServer {
    try await FakeServer(options) { sql, peer in
        if let reply = try await respond(sql, peer) { return reply }
        if sql == "SELECT @@lower_case_table_names" { return .rows([FakeShop.integer], [[ignoresCase ? "1" : "0"]]) }
        if sql == FakeShop.defaults { return FakeShop.defaults(collation) }
        return sql.hasPrefix("INSERT") ? .ok(affected: UInt64(sql.components(separatedBy: "),(").count)) : nil
    }
}

@discardableResult
func restore(_ file: ScratchFile, into session: MySQLSession, _ options: RestoreOptions = RestoreOptions(), log: ProgressLog = ProgressLog()) async throws -> DumpReport {
    let input = try file.reader
    let inspection = try await SQLScriptInspector.inspect(input, dialect: .mysql).dump
    return try await session.restore(inspection, from: input, options: options, progress: log.handler)
}

func restore(_ text: String, on server: FakeServer, _ options: RestoreOptions = RestoreOptions()) async throws -> DumpReport {
    try await restore(try ScratchFile(text), into: try await connect(server), options)
}

extension FakeServer {
    /// What came from the file: everything between the settings of the driver and the reset at the end.
    var restored: [String] {
        let all = statements
        guard let start = all.lastIndex(of: "SET SESSION net_write_timeout = 86400"), let end = all.lastIndex(of: FakeServer.reset) else { return [] }
        return Array(all[(start + 1)..<end])
    }
    /// Nothing but questions about the server got there.
    var isUntouched: Bool { userStatements.allSatisfy { $0 == "SELECT @@lower_case_table_names" || $0 == FakeServer.reset } }
}

@Suite(.timeLimit(.minutes(1))) struct RestoreTests {
    /// The form of a file of `mysqldump --databases shop --routines`, by its documentation.
    private static let file = """
        -- MySQL dump 10.13  Distrib 8.0.36, for macos14 (arm64)
        --
        -- Host: localhost    Database: shop
        -- ------------------------------------------------------
        -- Server version\t8.0.36

        /*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
        /*!50503 SET NAMES utf8mb4 */;
        /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
        CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;

        USE `shop`;
        DROP TABLE IF EXISTS `users`;
        CREATE TABLE `users` (
          `id` int NOT NULL
        ) ENGINE=InnoDB;
        LOCK TABLES `users` WRITE;
        /*!40000 ALTER TABLE `users` DISABLE KEYS */;
        INSERT INTO `users` VALUES (1),(2),(3);
        INSERT INTO `users` VALUES (4);
        UNLOCK TABLES;
        /*!50003 SET character_set_client  = latin1 */ ;
        DELIMITER ;;
        /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`%`*/ /*!50003 TRIGGER `stamp` BEFORE INSERT ON `users` FOR EACH ROW BEGIN SET @a = 1; END */;;
        DELIMITER ;
        /*!50001 CREATE ALGORITHM=UNDEFINED */
        /*!50013 DEFINER='root'@'localhost' SQL SECURITY DEFINER */
        /*!50001 VIEW `names` AS select 1 AS `id` */;
        /*!40101 SET SQL_MODE=@OLD_SQL_MODE */;

        -- Dump completed on 2026-12-22 10:00:00

        """

    @Test func sendsWhatTheFileHas() async throws {
        let server = try await restoreTarget(), log = ProgressLog(), file = try ScratchFile(Self.file)
        let session = try await connect(server)
        let report = try await restore(file, into: session, log: log)
        #expect(server.restored == [
            "/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */", "/*!50503 SET NAMES utf8mb4 */", "/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */",
            "DROP TABLE IF EXISTS `users`", "CREATE TABLE `users` (\n  `id` int NOT NULL\n) ENGINE=InnoDB", "LOCK TABLES `users` WRITE", "/*!40000 ALTER TABLE `users` DISABLE KEYS */",
            "INSERT INTO `users` VALUES (1),(2),(3)", "INSERT INTO `users` VALUES (4)", "UNLOCK TABLES", "/*!50003 SET character_set_client  = latin1 */",
            // Without the accounts, which may not exist here.
            "/*!50003 CREATE*/ /*!50017 */ /*!50003 TRIGGER `stamp` BEFORE INSERT ON `users` FOR EACH ROW BEGIN SET @a = 1; END */",
            "/*!50001 CREATE ALGORITHM=UNDEFINED */\n/*!50013  SQL SECURITY DEFINER */\n/*!50001 VIEW `names` AS select 1 AS `id` */",
            "/*!40101 SET SQL_MODE=@OLD_SQL_MODE */",
        ])
        #expect(report == DumpReport(objects: 3, items: 4, bytes: Int64(Self.file.utf8.count)))
        #expect(log.all.first == DumpProgress(current: "Checking the file", totalObjects: 2, totalBytes: report.bytes))
        #expect(log.all.last == DumpProgress(completedObjects: 2, totalObjects: 2, bytes: report.bytes, totalBytes: report.bytes))
        #expect(log.all.compactMap(\.current) == ["Checking the file", "users", "CREATE TRIGGER stamp", "names"])

        // And the session is a new one: nothing that the file set is left.
        let statements = server.statements, end = try #require(statements.lastIndex(of: FakeServer.reset))
        #expect(statements[(end + 1)...].contains("SET NAMES utf8mb4"))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.notices == [])
        #expect(server.connections.count == 1)
    }

    @Test func keepsTheOwners() async throws {
        let server = try await restoreTarget()
        _ = try await restore(Self.file, on: server, RestoreOptions(skipsOwnership: false))
        #expect(server.restored.contains { $0.contains("DEFINER=`root`@`%`") } && server.restored.contains { $0.contains("DEFINER='root'@'localhost'") })
    }

    @Test(arguments: [
        ("CREATE DEFINER=root@localhost PROCEDURE p() SELECT 1", "CREATE  PROCEDURE p() SELECT 1"),
        ("CREATE DEFINER = CURRENT_USER() FUNCTION f() RETURNS int RETURN 1", "CREATE  FUNCTION f() RETURNS int RETURN 1"),
        ("CREATE OR REPLACE ALGORITHM=MERGE DEFINER=`a``b`@`%` SQL SECURITY INVOKER VIEW v AS SELECT 1", "CREATE OR REPLACE ALGORITHM=MERGE  SQL SECURITY INVOKER VIEW v AS SELECT 1"),
        ("CREATE /* DEFINER=x */ DEFINER=admins EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 'DEFINER=y'", "CREATE /* DEFINER=x */  EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 'DEFINER=y'"),
        ("ALTER DEFINER=root@`%` VIEW v AS SELECT 1", "ALTER  VIEW v AS SELECT 1"),
        ("CREATE TABLE t (definer int) COMMENT 'DEFINER=x'", "CREATE TABLE t (definer int) COMMENT 'DEFINER=x'"),
    ]) func definers(written: String, sent: String) async throws {
        let server = try await restoreTarget()
        _ = try await restore(written + ";\n", on: server)
        #expect(server.restored == [sent])
    }

    @Test func privileges() async throws {
        let text = "GRANT SELECT ON shop.* TO ana;\nREVOKE SELECT ON shop.* FROM ana;\nCREATE TABLE a (id int);\n"
        let server = try await restoreTarget()
        #expect(try await restore(text, on: server).warnings == ["Left out: 2 statements that give or take privileges."])
        #expect(server.restored == ["CREATE TABLE a (id int)"])
        let other = try await restoreTarget()
        #expect(try await restore(text, on: other, RestoreOptions(skipsOwnership: false)).warnings.isEmpty)
        #expect(other.restored.count == 3)
    }

    /// `mysqldump` writes binary values as they are, and a file can be in any character set.
    @Test func bytesThatAreNotText() async throws {
        var bytes = Data("SET NAMES latin1;\nINSERT INTO `a\u{f1}` VALUES (_binary '".utf8)
        let value: [UInt8] = [0xFF, 0xFE, 0x80, 0x5C, 0x30, 0x5C, 0x27, 0x3B, 0xC3]
        bytes.append(contentsOf: value + Array("');\n".utf8))
        let server = try await restoreTarget()
        try await restore(try ScratchFile(bytes), into: try await connect(server), RestoreOptions(replacesExisting: true))
        let messages = server.messages
        #expect(messages.contains(Data("INSERT INTO `a\u{f1}` VALUES (_binary '".utf8) + value + Data("')".utf8)))
        #expect(messages.contains(Data("TRUNCATE TABLE `a\u{f1}`".utf8)))
    }

    /// What one of our files has is what gets to the other server.
    @Test func roundTrip() async throws {
        let shop = FakeShop(
            tables: [.init(name: "a", columns: [("x", "blob", "")], wire: [FakeColumn(name: "x", type: 252, characterSet: 63)], rows: [[.bytes([0, 255])], [nil]], definition: "CREATE TABLE `a` (`x` blob)"),
                     .init(name: "v", type: "VIEW", engine: nil, definition: "CREATE DEFINER=`root`@`%` VIEW `v` AS select 1 AS `id`")],
            code: [.init(kind: "PROCEDURE", name: "p", definition: "CREATE DEFINER=`root`@`%` PROCEDURE `p`() BEGIN SELECT ';;'; SELECT '$$'; END", sqlMode: "ANSI_QUOTES")])
        let copy = try await dump(shop), server = try await restoreTarget()
        let report = try await restore(copy.file, into: try await connect(server), RestoreOptions(skipsOwnership: false))
        #expect(try server.restored == copy.file.statements.map { String(decoding: $0, as: UTF8.self) })
        #expect(server.restored.contains("CREATE DEFINER=`root`@`%` PROCEDURE `p`() BEGIN SELECT ';;'; SELECT '$$'; END"))
        #expect(report.objects == copy.report.objects && report.warnings.isEmpty)
    }

    // MARK: Refusals, before anything changes

    @Test(arguments: [
        ("CREATE TABLE a (id int);\n\\! touch /tmp/x\n", "Line 2: \\! is a command for psql or mysql, which are not used in a restore. Nothing was changed."),
        ("CREATE TABLE a (id int);\nsource /etc/passwd\n", "Line 2: source is a command for psql or mysql, which are not used in a restore. Nothing was changed."),
        ("CREATE TABLE a (id int);\nLOAD DATA LOCAL INFILE '/etc/passwd' INTO TABLE a;\n", "Line 2: LOAD DATA LOCAL reads a file of this Mac, which is not allowed in a restore. Nothing was changed."),
        ("CREATE TABLE a (id int);\nUSE other;\n", "Line 2: the file is for the database “other”, and this restore is only for “shop”. Choose that database as the target, or make the copy without “--databases”. Nothing was changed."),
        ("/*!50001 CREATE DATABASE /*!32312 IF NOT EXISTS*/ `other` */;\n", "Line 1: the file is for the database “other”, and this restore is only for “shop”. Choose that database as the target, or make the copy without “--databases”. Nothing was changed."),
        ("/*!40000 DROP DATABASE IF EXISTS `shop`*/;", "Line 1: DROP DATABASE deletes a whole database, which is not allowed in a restore. Make the copy without “--add-drop-database”. Nothing was changed."),
        ("CREATE TABLE a (id int);\nCREATE TABLE other.a (id int);\n", "Line 2: CREATE TABLE other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("INSERT IGNORE INTO `other`.`a` VALUES (1);\n", "Line 1: INSERT INTO other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("DROP TABLE IF EXISTS `other`.`a`;\n", "Line 1: DROP TABLE other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("TRUNCATE TABLE other.a;\n", "Line 1: TRUNCATE other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("DELETE FROM other.a;\n", "Line 1: DELETE FROM other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("LOAD DATA INFILE '/tmp/x' INTO TABLE other.a;\n", "Line 1: LOAD other.a is in the database “other”, and this restore is only for “shop”. Nothing was changed."),
        ("CREATE TABLE a (id int);\nINSERT INTO a VALUES ('x", "The file is cut: the string that starts in line 2 never ends. Nothing was changed."),
    ]) func refusals(text: String, message: String) async throws {
        let server = try await restoreTarget(), file = try ScratchFile(text)
        let error = await failure { try await connect(server).restore(DumpInspection(format: .sql), from: try file.reader, options: RestoreOptions(replacesExisting: true)) { _ in } }
        #expect(error?.localizedDescription == message)
        #expect(server.isUntouched)
    }

    /// The same database by its name is fine, also with other letters if the server ignores them.
    @Test func theTargetByItsName() async throws {
        let text = "CREATE DATABASE `SHOP`;\nUSE `SHOP`;\nALTER DATABASE CHARACTER SET utf8mb4;\nALTER DATABASE `SHOP` CHARACTER SET utf8mb4;\nINSERT INTO SHOP.a VALUES (1);\nINSERT INTO `odd.name` VALUES (1);\n"
        let server = try await restoreTarget(ignoresCase: true)
        _ = try await restore(text, on: server)
        #expect(server.restored == ["ALTER DATABASE CHARACTER SET utf8mb4", "ALTER DATABASE `SHOP` CHARACTER SET utf8mb4", "INSERT INTO SHOP.a VALUES (1)", "INSERT INTO `odd.name` VALUES (1)"])
        let strict = try await restoreTarget()
        #expect(await failure { try await restore(text, on: strict) } != nil)
        #expect(strict.isUntouched)
    }

    @Test func statementsLargerThanTheServerTakes() async throws {
        let server = try await restoreTarget(.init(maxAllowedPacket: 2000))
        let error = await failure { try await restore("CREATE TABLE a (x text);\n\nINSERT INTO a VALUES ('\(String(repeating: "x", count: 3000))');\n", on: server) }
        #expect(error?.localizedDescription == "The statement of line 3 takes 3,026 bytes and the server accepts 2,000 at most (max_allowed_packet). Nothing was changed.")
        #expect(server.isUntouched)
    }

    @Test func sessionsAndFilesThatCannotRestore() async throws {
        let server = try await restoreTarget(), file = try ScratchFile("SELECT 1;")
        func message(_ inspection: DumpInspection, _ purpose: SessionPurpose = .agent(readOnly: false), database: String? = "shop") async -> String? {
            await failure { try await connect(server, purpose, config(server, database: database)).restore(inspection, from: try file.reader, options: RestoreOptions()) { _ in } }?.localizedDescription
        }
        #expect(await message(DumpInspection(format: .postgresCustom)) == "Only an SQL file can be restored in MySQL.")
        #expect(await message(DumpInspection(format: .sql, engine: .postgres)) == "The file is for PostgreSQL, not for MySQL.")
        #expect(await message(DumpInspection(format: .sql), .agent(readOnly: true)) == "This connection is read-only.")
        #expect(await message(DumpInspection(format: .sql), database: nil) == "Choose a database first.")
        #expect(await message(DumpInspection(format: .sql), database: "mysql")?.contains("belongs to the server") == true)
        #expect(server.isUntouched)
    }

    @Test func emptyFile() async throws {
        let server = try await restoreTarget()
        #expect(try await restore("-- nothing\n", on: server) == DumpReport(objects: 0, items: 0, bytes: 11))
    }
}
