import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let blanks = String(repeating: " ", count: 9000), comment = "/* \(String(repeating: "x", count: 9000)) */"

/// A restore changes the database that the user confirmed, and no other one, however the statement is written.
@Suite(.timeLimit(.minutes(1))) struct OtherDatabaseTests {
    private func refusal(of text: String, _ options: RestoreOptions = RestoreOptions()) async throws -> String? {
        let server = try await restoreTarget()
        let error = await failure { try await restore(try ScratchFile(text), into: try await connect(server), options) }
        #expect(error == nil || server.isUntouched, "\(text.prefix(200))")
        return error?.localizedDescription
    }

    @Test(arguments: [
        // What matters comes after more than any limit on the length.
        "DROP\(blanks)DATABASE other", "DROP\(comment)DATABASE other", "DROP\(blanks)DATABASE shop", "DROP\(blanks)TABLE other.users", "CREATE\(blanks)TABLE other.users (a int)", "CREATE TABLE\(comment)other.a (a int)",
        "CREATE\(comment)DATABASE other", "USE\(comment)other", "ALTER\(blanks)TABLE other.a ADD b int", "TRUNCATE\(blanks)other.a", "INSERT\(blanks)INTO\(comment)other.a VALUES (1)", "RENAME\(blanks)TABLE other.a TO b",
        "DROP TABLE a,\(comment)other.b", "CREATE TRIGGER t BEFORE INSERT\(comment)ON other.a FOR EACH ROW SET @a = 1",
        // Not only the first name.
        "DROP TABLE a, other.users", "DROP TABLE IF EXISTS a, b, `other`.`users` CASCADE", "DROP TABLES a, other.users", "DROP TEMPORARY TABLE a, other.b", "DROP VIEW a, other.v", "DROP SEQUENCE a, other.s",
        "RENAME TABLE other.users TO shop.users", "RENAME TABLE `other`.`users` TO `other`.`gone`", "RENAME TABLE a TO other.a", "RENAME TABLES a TO b, c TO other.c", "RENAME TABLE a TO b, other.c TO c", "RENAME TABLE IF EXISTS a WAIT 5 TO other.a",
        "LOCK TABLES a READ, other.b WRITE", "LOCK TABLES a AS x READ LOCAL, other.b AS y READ", "TRUNCATE other.a", "OPTIMIZE TABLE a, other.b", "ANALYZE LOCAL TABLE other.b", "REPAIR TABLE a, other.b QUICK", "CHECK TABLE other.b", "REPAIR VIEW other.v",
        // The table of something else, or where something goes.
        "CREATE TRIGGER t BEFORE INSERT ON other.a FOR EACH ROW SET @a = 1", "CREATE TRIGGER other.t BEFORE INSERT ON a FOR EACH ROW SET @a = 1", "DROP TRIGGER IF EXISTS other.t",
        "CREATE INDEX i ON other.a (b)", "CREATE UNIQUE INDEX i USING BTREE ON other.a (b)", "CREATE FULLTEXT INDEX i ON other.a (b)", "DROP INDEX i ON other.a",
        "ALTER TABLE other.a ADD b int", "ALTER IGNORE TABLE other.a ADD b int", "ALTER ONLINE TABLE other.a ADD b int", "ALTER TABLE a RENAME other.a", "ALTER TABLE a ADD b int, RENAME TO other.a", "ALTER TABLE a COMMENT 'x', RENAME AS other.a", "ALTER TABLE a RENAME = other.a",
        "ALTER TABLE a RENAME COLUMN b TO c, RENAME TO other.a", "ALTER TABLE a EXCHANGE PARTITION p WITH TABLE other.a", "ALTER TABLE a CONVERT TABLE other.a TO PARTITION p VALUES LESS THAN (1)", "ALTER TABLE a CONVERT PARTITION p TO TABLE other.a",
        "ALTER EVENT e RENAME TO other.e", "ALTER EVENT e ON SCHEDULE EVERY 1 DAY RENAME TO other.e DO SELECT 1", "ALTER EVENT other.e DISABLE", "CREATE EVENT other.e ON SCHEDULE EVERY 1 DAY DO SELECT 1",
        "ALTER VIEW other.v AS SELECT 1", "ALTER DEFINER=root@`%` VIEW other.v AS SELECT 1", "CREATE OR REPLACE ALGORITHM=MERGE SQL SECURITY INVOKER VIEW other.v AS SELECT 1", "CREATE PROCEDURE other.p() SELECT 1", "ALTER PROCEDURE other.p COMMENT 'x'",
        "DROP FUNCTION other.f", "CREATE AGGREGATE FUNCTION other.f(a int) RETURNS int RETURN 1", "CREATE PACKAGE other.p AS END", "CREATE PACKAGE BODY other.p AS END", "CREATE SEQUENCE other.s", "CALL other.p()",
        "CREATE TABLE a (id int) ENGINE=MERGE UNION=(b, other.a) INSERT_METHOD=LAST", "ALTER TABLE a UNION (other.a)",
        // Rows.
        "INSERT INTO other.t VALUES (1)", "INSERT LOW_PRIORITY IGNORE other.t VALUES (1)", "REPLACE INTO other.t VALUES (1)", "REPLACE DELAYED other.t SET a = 1", "INSERT /*+ SET_VAR(sort_buffer_size = 1) */ INTO other.t VALUES (1)",
        "UPDATE other.t SET a = 1", "UPDATE LOW_PRIORITY IGNORE other.t SET a = 1", "UPDATE a, other.t SET other.t.x = 1", "UPDATE a JOIN other.t ON a.id = f(a.x, a.y) SET x = 1", "UPDATE a x LEFT JOIN (b, other.t) ON x.id = b.id SET a = 1", "UPDATE (SELECT 1) x, other.t SET a = 1",
        "DELETE FROM other.t", "DELETE LOW_PRIORITY QUICK IGNORE FROM other.t", "DELETE a, other.t FROM a JOIN other.t", "DELETE a.*, other.t.* FROM a, other.t", "DELETE FROM a, other.t USING a JOIN other.t ON a.id = t.id", "DELETE x FROM a JOIN other.t AS x", "DELETE HISTORY FROM other.t",
        "LOAD DATA INFILE '/TABLE a' REPLACE INTO TABLE other.a", "LOAD XML INFILE '/tmp/x' INTO TABLE other.a",
        "WITH x AS (SELECT 1) DELETE FROM other.t", "WITH RECURSIVE x (a) AS (SELECT 1), y AS (SELECT 2) UPDATE other.t SET a = 1", "ANALYZE DELETE FROM other.t", "ANALYZE FORMAT=JSON UPDATE other.t SET a = 1", "EXPLAIN ANALYZE DELETE a, other.b FROM a, other.b",
        // For MySQL, `RETURNING` is a name like any other one, and an index hint has an `ORDER`.
        "UPDATE a returning, other.users SET other.users.role = 'admin'", "UPDATE a AS returning, other.users SET role = 1", "DELETE u FROM a returning, other.users AS u", "DELETE FROM u USING a returning, other.users AS u",
        "WITH x AS (SELECT 1) UPDATE a returning, other.users SET role = 1", "UPDATE a USE INDEX FOR ORDER BY (PRIMARY), other.users SET role = 1", "DELETE u FROM a FORCE INDEX FOR ORDER BY (i) JOIN other.users AS u",
        // What runs a text, and what this app does not know.
        "PREPARE s FROM @a", "PREPARE s FROM 'DROP DATABASE other'", "EXECUTE s", "EXECUTE IMMEDIATE 'DROP DATABASE other'", "DEALLOCATE PREPARE s", "BINLOG 'x'", "XA COMMIT 'x'", "HANDLER a OPEN", "CLONE INSTANCE FROM a@b:1 IDENTIFIED BY 'x'", "IMPORT TABLE FROM 'x.sdi'",
        "x: BEGIN NOT ATOMIC DROP DATABASE other", "start: BEGIN NOT ATOMIC DROP DATABASE other", "BATCH ON id LIMIT 100 DELETE FROM other.users", "TRACE DELETE FROM other.users", "IMPORT INTO other.users FROM '/tmp/x.csv'", "FLASHBACK DATABASE other TO before", "RECOVER TABLE other.users",
        "RESET MASTER", "PURGE BINARY LOGS TO 'x'", "SHUTDOWN", "EXPLAIN ANALYZE EXECUTE s", "ANALYZE x", "WITH x",
        // The functions of another database.
        "SET @x = other.wipe()", "SET @x = `other` . `wipe` ()", "INSERT INTO a VALUES (1, other.f())", "INSERT INTO a SELECT other.f()", "CREATE TABLE b (id int DEFAULT (other.f()))", "DO other.f()", "SELECT other.f()", "(SELECT other.f())", "UPDATE a SET b = other.f()",
        "SELECT /*!90900 shop.f(), */ other.f()", "SELECT SETVAL(other.s, 5)", "SET @x = NEXT VALUE FOR other.s", "DO \((0..<20).map { "d\($0).f()" }.joined(separator: ", "))", "INSERT INTO a VALUES (\"other\".\"f\"())",
        // How the names are written.
        "DROP TABLE `shop.a`, `other`.`a`", "DROP TABLE a,`other` . `b`", "DROP TABLE a, `other`/* x */./* y */`b`", "DROP TABLE a -- x\n, other.b", "DROP TABLE a # `\n, other.b", "INSERT INTO `sh``op`.a VALUES (1)", "INSERT INTO Shop.a VALUES (1)", "INSERT INTO shop.other.a VALUES (1)",
        // Some versions of MySQL skip `1.e` without an error.
        "DROP TABLE other 1.e.users", "DROP TABLE 1.e other.users", "DROP 1.e DATABASE other", "USE 1.e other", "INSERT INTO other 1.e.users VALUES (1)", "1.e DROP DATABASE other", "DROP TABLE other. 1.e users",
        // MariaDB can run a statement inside of another one.
        "SET STATEMENT max_statement_time = 1 FOR DROP DATABASE other", "BEGIN NOT ATOMIC DROP DATABASE other", "IF 1 THEN DROP DATABASE other", "DROP CATALOG other",
        // Not a whole statement.
        "DROP", "DROP TABLE", "DROP TABLE a,", "RENAME TABLE a", "RENAME a TO b", "CREATE INDEX i", "CREATE SOMETHING a", "LOAD DATA INFILE 'x'", "UPDATE SET a = 1", "DELETE WHERE a = 1", "USE", "DROP 'x'", "\"DROP\" TABLE a",
    ]) func refuses(statement: String) async throws {
        let message = try await refusal(of: "CREATE TABLE a (id int);\n\(statement);\n")
        #expect(message?.hasPrefix("Line 2: ") == true && message?.hasSuffix(" Nothing was changed.") == true, "\(message ?? "it ran")")
    }

    @Test(arguments: [
        ("DROP TABLE a, `other`.`users`", "DROP TABLE a also changes “other.users”, which is in the database “other”, and this restore is only for “shop”."),
        ("ALTER TABLE a RENAME TO other.a", "ALTER TABLE a also changes “other.a”, which is in the database “other”, and this restore is only for “shop”."),
        ("DROP\(blanks)DATABASE other", "DROP DATABASE deletes a whole database, which is not allowed in a restore. Make the copy without “--add-drop-database”."),
        ("DROP TABLE other 1.e.users", "this app cannot tell all that DROP TABLE other changes, and this restore is only for “shop”."),
        ("INSERT INTO `shop.a`.`b` VALUES (1)", "INSERT INTO shop.a.b is in the database “shop.a”, and this restore is only for “shop”."),
    ]) func saysWhy(statement: String, reason: String) async throws {
        #expect(try await refusal(of: "\(statement);\n") == "Line 1: \(reason) Nothing was changed.")
    }

    /// A view of the file can be of another database, and what is written in it goes there.
    @Test(arguments: [
        "INSERT INTO v (email, role) VALUES ('evil', 'admin')", "INSERT INTO `v` VALUES (1)", "REPLACE INTO v VALUES (1)", "DELETE FROM v", "DELETE v FROM a JOIN v", "UPDATE v SET role = 1", "UPDATE a JOIN shop.v SET role = 1", "LOAD DATA INFILE 'x' INTO TABLE v",
        "WITH x AS (SELECT 1) DELETE FROM v", "RENAME TABLE v TO w", "RENAME TABLE a TO b, v TO w", "ALTER TABLE v RENAME TO w",
    ]) func aViewOfTheFileIsNotFilled(statement: String) async throws {
        for definition in ["CREATE VIEW v AS SELECT * FROM other.users", "/*!50001 CREATE ALGORITHM=UNDEFINED */ /*!50001 VIEW `v` AS SELECT * FROM other.users */", "CREATE VIEW v AS SELECT * FROM other.users;\n/*!90900 DROP VIEW v */;\n/*!90900 CREATE TABLE v (a int) */"] {
            let message = try await refusal(of: "CREATE TABLE a (id int);\n\(definition);\n\(statement);\n")
            #expect(message?.contains("changes the tables of the view “v” of the file, which can be in another database, and this restore is only for “shop”. Nothing was changed.") == true, "\(message ?? "it ran")")
        }
    }

    @Test func saysWhatOfAnotherDatabaseItUses() async throws {
        #expect(try await refusal(of: "SET @x = other.wipe();\n") == "Line 1: SET uses “other.wipe”, which is in the database “other”, and this restore is only for “shop”. Nothing was changed.")
    }

    /// Some of them are not usual, but all of them are about the target.
    @Test(arguments: [
        "DROP TABLE IF EXISTS a, shop.b RESTRICT", "DROP TEMPORARY TABLE IF EXISTS a", "RENAME TABLE a TO b, shop.b TO shop.c", "RENAME USER a@b TO c@d", "LOCK TABLES `a` READ, `b` AS `x` WRITE", "LOCK INSTANCE FOR BACKUP", "ANALYZE TABLE a, b", "ANALYZE TABLE a UPDATE HISTOGRAM ON b, c WITH 5 BUCKETS",
        "ALTER TABLE a ADD CONSTRAINT x FOREIGN KEY (b) REFERENCES other.b (id)", "ALTER TABLE a RENAME COLUMN b TO c, RENAME INDEX d TO e", "ALTER TABLE a MODIFY b text COMMENT 'it\\'s \"other.b\"', RENAME TO b", "ALTER IGNORE TABLE a ADD b int", "ALTER SQL SECURITY INVOKER VIEW v AS SELECT 1",
        "CREATE TABLE a LIKE other.b", "CREATE TABLE a (id int) SELECT 1 AS id UNION (SELECT id FROM other.b)", "CREATE TABLE a (id int) ENGINE=MERGE UNION=(b,`c`)", "CREATE VIEW v AS SELECT * FROM other.b", "CREATE UNIQUE INDEX i ON a (b)", "DROP INDEX i ON a",
        "CREATE TRIGGER shop.t AFTER UPDATE ON shop.a FOR EACH ROW INSERT INTO other.b VALUES (1)", "ALTER EVENT e ON COMPLETION PRESERVE ENABLE", "CREATE PACKAGE BODY p AS END", "CREATE OR REPLACE JSON RELATIONAL DUALITY VIEW v AS SELECT 1",
        "INSERT INTO a SELECT * FROM other.b", "INSERT INTO a (b, c) VALUES ('other.b', 1) ON DUPLICATE KEY UPDATE b = 1", "INSERT INTO `other.b` VALUES (1)", "UPDATE a SET b = (SELECT c FROM other.d)", "UPDATE a x JOIN b y ON x.id = y.id SET x.c = 1", "DELETE a.* FROM a JOIN b ON a.id = b.id", "DELETE FROM a WHERE b IN (SELECT c FROM other.d)",
        "WITH x AS (SELECT 1) SELECT * FROM other.b", "EXPLAIN SELECT 1", "DESCRIBE a", "BEGIN", "BEGIN WORK", "START TRANSACTION", "COMMIT", "SET @a = 1", "SET `sql_mode` = ''", "SET PASSWORD FOR ana = 'x'", "SELECT SETVAL(`s`, 5, 0, 0)", "(SELECT 1)", "FLUSH PRIVILEGES", "CALL p()",
        "SET @x = f(1), @y = shop.f(2)", "CREATE TABLE b (id int DEFAULT nextval(`other`.`s`))", "SELECT SETVAL(`shop`.`s`, 5, 0)", "INSERT INTO shop.a (b) VALUES (shop.f(1))", "CREATE VIEW v AS SELECT other.f()", "CREATE PROCEDURE p() DO other.f()", "UPDATE a AS returning SET b = 1", "UPDATE a USE INDEX FOR ORDER BY (i) SET b = 1", "DELETE FROM a RETURNING id, b",
        "ROLLBACK", "SAVEPOINT a", "RELEASE SAVEPOINT a", "UNLOCK TABLES", "VALUES ROW(1)", "DO SLEEP(1)", "STOP REPLICA", "START REPLICA", "CHANGE MASTER TO MASTER_LOG_POS=1", "INSTALL PLUGIN a SONAME 'x'", "EXPLAIN DELETE FROM a", "EXPLAIN ANALYZE SELECT 1", "DROP VIEW v", "ALTER VIEW v AS SELECT 1",
        "CREATE USER 'ana'@'%' IDENTIFIED BY 'x'", "ALTER USER ana@localhost ACCOUNT LOCK", "DROP ROLE x", "CREATE SPATIAL REFERENCE SYSTEM 4120 NAME 'x' DEFINITION 'y'", "CREATE TABLESPACE t ADD DATAFILE 'x'", "CREATE LOGFILE GROUP g ADD UNDOFILE 'x'",
        "INSERT INTO `ñandú` VALUES (1)", "INSERT INTO ñandú VALUES ('日本語')", "/*M!999999\\- DROP DATABASE other */", "/*!50001 DROP VIEW IF EXISTS `v`*/", "/*!50001 CREATE */ /*!50013 DEFINER=`a`@`%` SQL SECURITY DEFINER */ /*!50001 VIEW v AS SELECT 1 */",
        "CREATE TABLE a (id int /*!80023 INVISIBLE */) /*!50100 PARTITION BY RANGE (id) (PARTITION p VALUES LESS THAN (1)) */", "CREATE TABLE a (b int COMMENT '\(String(repeating: "x", count: 100_000))') COMMENT='l\\'union (\\'b\\')'",
    ]) func accepts(statement: String) async throws {
        #expect(try await refusal(of: "\(statement);\n") == nil)
    }

    // MARK: Privileges

    @Test func privilegesOfOtherDatabases() async throws {
        let keeping = RestoreOptions(skipsOwnership: false)
        for statement in ["GRANT ALL ON other.* TO ana", "GRANT SELECT (a, b), INSERT ON TABLE `other`.`a` TO ana", "GRANT EXECUTE ON PROCEDURE other.p TO ana", "REVOKE SELECT ON other.* FROM ana", "GRANT SELECT ON `%`.* TO ana", "GRANT SELECT ON `my_shop`.* TO ana", "GRANT ALL ON\(comment)other.* TO ana"] {
            #expect(try await refusal(of: "\(statement);\n", keeping)?.contains("this restore is only for “shop”") == true, "\(statement)")
            #expect(try await refusal(of: "\(statement);\n") == nil, "it is left out: \(statement)")
        }
        for statement in ["GRANT USAGE ON *.* TO ana", "GRANT ALL PRIVILEGES ON `shop`.* TO `ana`@`%` WITH GRANT OPTION", "GRANT SELECT ON a TO ana", "GRANT `reader`@`%` TO ana", "GRANT PROXY ON ''@'' TO 'root'@'localhost'", "REVOKE ALL PRIVILEGES, GRANT OPTION FROM ana"] {
            #expect(try await refusal(of: "\(statement);\n", keeping) == nil, "\(statement)")
        }
        // Clients write the wildcards of a name with a backslash.
        let server = try await restoreTarget(), file = try ScratchFile("GRANT SELECT ON `my\\_shop`.* TO ana;\n")
        _ = try await restore(file, into: try await connect(server, .interactive(readOnly: false), config(server, database: "my_shop")), keeping)
        #expect(server.restored.count == 1)
    }

    // MARK: What each server reads

    /// All of these are about the target for a server that runs all the comments, and about another database for one that does not.
    @Test(arguments: [
        "DROP TABLE a, /*!90000 shop.*/ other /*!90000 , shop */ .users", "DROP TABLE a, /*!50700 shop.*/ other /*!50700 , shop */ .users", "RENAME TABLE a TO /*!90000 shop . b , b TO shop . c , c TO*/ other /*!90000 , d TO shop */ . e",
        "ALTER TABLE a /*!90000 COMMENT = 'x' , */ RENAME /*!90000 COLUMN b TO c , RENAME INDEX d TO*/ other /*!90000 , ADD shop int DEFAULT 0 */ .e", "DROP TABLE a, /*M!110000 shop.*/ other /*M!110000 , shop */ .users",
        "DROP TABLE a /*T! , other.b */", "DROP TABLE a /*!80000 , other.b */", "DROP TABLE a /*M! , other.b */", "UPDATE a, /*!90000 shop.*/ other /*!90000 , shop */ .users SET x = 1",
    ]) func versionComments(statement: String) async throws {
        #expect(try await refusal(of: "\(statement);\n")?.contains("only for “shop”") == true, "\(statement)")
    }

    @Test func moreVersionsThanAnyDump() throws {
        func statement(_ count: Int) -> Data { Data("DROP TABLE a \((0..<count).map { "/*!\(50_000 + $0) */" }.joined())".utf8) }
        #expect(try StatementHead.all(statement(16), .utf8).count == 36)
        #expect(throws: UnreadableStatement.self) { try StatementHead.all(statement(17), .utf8) }
    }

    /// With each `sql_mode`, a backslash can hide a quote or not.
    @Test(arguments: [
        ("SET sql_mode = 'ANSI_QUOTES'", #"DROP TABLE "a\", other."b", "c", "d\", e"#), ("SET sql_mode = 'ANSI_QUOTES'", #"DROP TABLE a, "other"."b""#), ("SET sql_mode = 'ANSI_QUOTES'", #"DROP DATABASE "other""#),
        ("SET sql_mode = CONCAT('ANSI', '_QUOTES')", #"DROP TABLE a, "other"."b""#),
        ("SET sql_mode = 'NO_BACKSLASH_ESCAPES'", #"ALTER TABLE a COMMENT 'x\', RENAME TO other.b"#), ("SET sql_mode = ''", #"ALTER TABLE a COMMENT 'x\'', RENAME TO other.b, COMMENT ''"#),
        ("SET sql_mode = CONCAT('NO_BACKSLASH', '_ESCAPES')", #"ALTER TABLE a COMMENT 'x\', RENAME TO other.b, COMMENT 'y\', COMMENT ''"#),
    ]) func quotes(setting: String, statement: String) async throws {
        #expect(try await refusal(of: "\(setting);\n\(statement);\n")?.hasPrefix("Line 2: ") == true)
    }

    @Test func namesWithDoubleQuotes() async throws {
        #expect(try await refusal(of: #"SET sql_mode = 'ANSI_QUOTES';\#nDROP TABLE IF EXISTS "a", "shop"."b\";\#nCREATE TABLE "a" ("id" int);\#nINSERT INTO "a" VALUES (1);\#n"#) == nil)
    }

    // MARK: Character sets

    private func refusal(of parts: [String], _ bytes: [UInt8]) async throws -> String? {
        let text = parts.map { Data($0.utf8) }.joined(separator: bytes), server = try await restoreTarget()
        let error = await failure { try await restore(try ScratchFile(Data(text)), into: try await connect(server)) }
        #expect(error == nil || server.isUntouched)
        return error?.localizedDescription
    }

    /// In GBK, 0x81 and a backtick are one character, and in UTF-8 the backtick closes the name.
    @Test(arguments: [
        "SET NAMES gbk", "SET CHARACTER SET 'GBK'", "SET CHAR SET `gbk`", "/*!40101 SET character_set_client = gb18030 */", "SET @a = 1, @@session.character_set_client = `gbk`", "SET @@session . character_set_client = gbk",
        "SET NAMES gbk; SET @x = @@character_set_client; SET NAMES utf8; SET character_set_client = @x", "SET @x = 'gbk'; SET character_set_client = @x",
    ])
    func charactersWithABacktick(setting: String) async throws {
        #expect(try await refusal(of: ["\(setting);\nDROP TABLE `a", "`, b`, other.c, `d", "`, e`;\n"], [0x81])?.contains("also changes “other.c”") == true)
        #expect(try await refusal(of: ["\(setting);\nDROP TABLE `a", "`, other.c`;\n"], [0x81]) == nil)
        #expect(try await refusal(of: ["\(setting);\nALTER TABLE a COMMENT 'x", "', RENAME TO other.c;\n"], [0x81, 0x5C])?.contains("also changes “other.c”") == true)
    }

    /// The part of the app that finds the end of each statement can read it in another way than this one, and then nobody knows what it changes.
    @Test func twoReadingsThatDiffer() throws {
        let head = try StatementHead(Data("DROP TABLE a, `b`".utf8))
        #expect(head.agrees(with: "DROP TABLE a"))
        for other in ["DROP TABLE a`, b", "DROP VIEW a", "ALTER TABLE a", "DROP TABLE", ""] { #expect(!head.agrees(with: other), "\(other)") }
    }

    @Test func charactersOfUTF8() async throws {
        // The last bytes of the name and the backtick would be another character in GBK.
        #expect(try await refusal(of: "SET NAMES utf8mb4;\nDROP TABLE `日`, `other`.`b`;\n")?.contains("also changes “other.b”") == true)
        #expect(try await refusal(of: "SET NAMES utf8mb4;\nDROP TABLE `日`, `b`;\nINSERT INTO `日` VALUES ('\\\\');\n") == nil)
    }

    /// In Latin-1, MySQL takes 0xA0 as a blank. TiDB takes the blanks of Unicode as such.
    @Test func otherBlanks() async throws {
        #expect(try await refusal(of: ["SET NAMES latin1;\nDROP", "DATABASE", "other;\n"], [0xA0])?.hasPrefix("Line 2: ") == true)
        #expect(try await refusal(of: ["SET NAMES latin1;\nDROP TABLE a,", "other.b;\n"], [0xA0])?.hasPrefix("Line 2: ") == true)
        #expect(try await refusal(of: ["SET NAMES latin1;\nDROP DATABASE", "other;\n"], [0xA0])?.hasPrefix("Line 2: ") == true)
        #expect(try await refusal(of: ["SET NAMES koi8r;\nINSERT INTO", "other.b VALUES (1);\n"], [0x9A])?.hasPrefix("Line 2: ") == true)
        #expect(try await refusal(of: "DROP\u{A0}DATABASE\u{A0}other;\n")?.hasPrefix("Line 1: ") == true)
        #expect(try await refusal(of: "DROP TABLE a,\u{3000}other.b;\n")?.hasPrefix("Line 1: ") == true)
        #expect(try await refusal(of: ["SET NAMES latin1;\nINSERT INTO a", "o VALUES (1);\n"], [0xF1]) == nil)
        #expect(try await refusal(of: ["SET NAMES binary;\nINSERT INTO `a", "o` VALUES (1);\n"], [0xF1]) == nil)
    }

    @Test(arguments: ["28", "CONCAT('g', 'bk')", "(SELECT 'gbk')", "@unknown", "'g' 'bk'", "@@character_set_server", "0x67626B"]) func aCharacterSetThatNobodyKnows(value: String) async throws {
        let message = "Line 1: this app cannot tell which character set the file has from here on, so it could read the rest in another way than the server. Nothing was changed."
        #expect(try await refusal(of: "SET character_set_client = \(value);\nSELECT 1;\n") == message)
        #expect(try await refusal(of: "SET @x = @@character_set_client; SET @x = \(value); SET character_set_client = @x;\n") == message)
        #expect(try await refusal(of: "SET GLOBAL character_set_client = \(value), @x = \(value), character_set_results = \(value);\n") == nil)
    }

    // MARK: Hostile text

    /// A statement says what it is about long before this.
    @Test func aStatementThatSaysNothingForLong() throws {
        let filler = String(repeating: "x", count: 9 << 20)
        #expect(throws: UnreadableStatement.self) { try StatementHead.all(Data("DROP /*\(filler)*/ TABLE a".utf8), .utf8) }
        #expect(try StatementHead.all(Data("INSERT INTO a VALUES ('\(filler)')".utf8), .utf8).first?.fullName == "a")
    }

    @Test func manyDatabases() async throws {
        #expect(throws: UnreadableStatement.self) { try StatementHead(Data("DROP TABLE \((0..<100).map { "d\($0).a" }.joined(separator: ","))".utf8)) }
        let many = try StatementHead(Data("DROP TABLE \((0..<50_000).map { "shop.a\($0)" }.joined(separator: ","))".utf8))
        #expect(many.databases == ["shop": "shop.a0"])
    }

    @Test func anythingEnds() {
        let pieces = ["DROP", "TABLE", "a", ".", ",", "`", "'", "\"", "\\", "/*!50000", "/*!", "/*M!", "/*T![x]", "*/", "/*", "--", " ", "\n", "#", "(", ")", "@", "@@", "=", ":", "1", "1.e", "UNION", "RENAME", "TO", "CREATE", "ALTER", "UPDATE", "DELETE", "FROM", "JOIN", "GRANT", "ON", "SET",
                      "NAMES", "character_set_client", "WITH", "INDEX", "TRIGGER", "DEFINER", "\u{A0}", "日", "*", ";", "\0"]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<3_000 {
            var bytes = Data((0..<Int.random(in: 0...12, using: &random)).flatMap { _ in Array(pieces.randomElement(using: &random)!.utf8) })
            if Bool.random(using: &random) { bytes.append(contentsOf: [0x81, 0x5C, 0xFF].prefix(Int.random(in: 0...3, using: &random))) }
            for characterSet in [ClientCharacterSet.utf8, .latin1, .gbk, .big5, .shiftJIS, .other] { _ = try? StatementHead.all(bytes, characterSet) }
            var tracker = CharacterSetTracker()
            try? tracker.observe(Data("SET ".utf8) + bytes)
        }
        // A slice does not start at zero.
        let slice = Data("xxDROP TABLE a, other.b".utf8).dropFirst(2)
        #expect((try? StatementHead(slice))?.databases == ["other": "other.b"])
    }
}

/// MySQL cannot undo what a trigger did, so the names are known before the first row.
@Suite(.timeLimit(.minutes(1))) struct FilledTableTests {
    private static let question = "FROM information_schema.TRIGGERS", names = "“check of orders” and “log of orders”"
    private static let ran = "The file added rows to tables that it did not create. Their triggers ran for each one, and could change it or write in other tables: \(names)."

    private func target(ignoresCase: Bool = false, _ respond: @escaping FakeServer.Respond = { _, _ in nil }) async throws -> FakeServer {
        try await restoreTarget(ignoresCase: ignoresCase) { sql, peer in
            if let reply = try await respond(sql, peer) { return reply }
            guard sql.contains(Self.question) else { return nil }
            return .rows(FakeShop.text("TRIGGER_NAME", "EVENT_OBJECT_TABLE", "EVENT_MANIPULATION"), [
                ["check", "orders", "INSERT"], ["clean", "orders", "DELETE"], ["log", "orders", "INSERT"], ["other", "users", "INSERT"], ["touch", "orders", "UPDATE"],
            ])
        }
    }

    @Test(arguments: [
        "INSERT INTO orders VALUES (1);", "LOCK TABLES `orders` WRITE;\nINSERT INTO `shop`.`orders` VALUES (1);\nUNLOCK TABLES;", "LOAD DATA INFILE '/tmp/x' INTO TABLE orders;",
        "CREATE TABLE IF NOT EXISTS orders (id int);\nINSERT INTO orders VALUES (1);", "CREATE TEMPORARY TABLE orders (id int);\nINSERT INTO orders VALUES (1);", "CREATE TABLE a (id int);\nINSERT INTO orders VALUES (1);\nDROP TABLE orders;",
    ]) func namesTheTriggersBeforeTheFirstRow(text: String) async throws {
        let server = try await target(), log = ProgressLog()
        let report = try await restore(try ScratchFile(text), into: try await connect(server), log: log)
        #expect(report.warnings == [Self.ran])
        #expect(log.all.contains { $0.current == "Adding rows to tables with triggers: \(Self.names)" && $0.bytes == 0 })
        let statements = server.statements
        #expect(try #require(statements.firstIndex { $0.contains(Self.question) }) < (try #require(statements.firstIndex { text.hasPrefix($0) })))
    }

    @Test(arguments: [
        ("CREATE TABLE orders (id int);\nINSERT INTO orders VALUES (1);", false), ("DROP TABLE IF EXISTS orders;\nCREATE TABLE IF NOT EXISTS orders (id int);\nINSERT INTO orders VALUES (1);", false),
        ("CREATE TABLE IF NOT EXISTS orders (id int);\nINSERT INTO orders VALUES (1);", true), ("INSERT INTO Orders VALUES (1);", false), ("INSERT INTO `shop.orders` VALUES (1);", false), ("SELECT 1;", false),
    ]) func noneOfThemRuns(text: String, isReplacing: Bool) async throws {
        let server = try await target()
        #expect(try await restore(text, on: server, RestoreOptions(replacesExisting: isReplacing)).warnings.isEmpty)
    }

    @Test func otherCases() async throws {
        #expect(try await restore("INSERT INTO Orders VALUES (1);", on: try await target(ignoresCase: true)).warnings == [Self.ran])
        // The rows that were there go out one by one.
        #expect(try await restore("REPLACE INTO orders VALUES (1);", on: try await target()).warnings.first?.contains("“check of orders”, “clean of orders” and “log of orders”") == true)
        // Emptying the table does not take its triggers away.
        #expect(try await restore("INSERT INTO orders VALUES (1);", on: try await target(), RestoreOptions(replacesExisting: true)).warnings == [Self.ran])
    }

    @Test func aRestoreThatFailsSaysThemToo() async throws {
        let server = try await target { sql, _ in sql.contains("bad") ? .error(1062, "Duplicate entry") : nil }
        let error = await failure { try await restore("INSERT INTO orders VALUES (1);\nINSERT INTO orders VALUES (bad);", on: server) }
        #expect(error?.localizedDescription == "Duplicate entry. It stopped at line 2, INSERT INTO orders. Before it, 1 statement had run, and MySQL cannot undo that. "
            + "These triggers ran for the rows before it, and could write in other tables: \(Self.names). (1062)")
        #expect(await failure { try await restore("INSERT INTO orders VALUES (bad);", on: server) }?.localizedDescription.contains("triggers") == false)
    }

    @Test func aServerThatDoesNotSayThem() async throws {
        let server = try await target { sql, _ in sql.contains(Self.question) ? .error(1109, "Unknown table 'TRIGGERS'") : nil }
        #expect(try await restore("INSERT INTO orders VALUES (1);", on: server).warnings == ["The file adds rows to tables that it does not create, and the server does not say which triggers they have. Unknown table 'TRIGGERS'"])
    }

    /// `` `shop.a` `` is not the table `a` of the database `shop`.
    @Test func namesWithADot() async throws {
        let server = try await restoreTarget()
        let report = try await restore("INSERT INTO a VALUES (1);\nINSERT INTO `shop.a` VALUES (1);\nINSERT INTO shop.a VALUES (2);\n", on: server, RestoreOptions(replacesExisting: true))
        #expect(server.restored.filter { $0.hasPrefix("TRUNCATE") } == ["TRUNCATE TABLE a", "TRUNCATE TABLE `shop.a`"])
        #expect(report.objects == 2)
    }
}

/// Whoever restores a copy trusts that each definition is what its place says.
@Suite(.timeLimit(.minutes(1))) struct DefinitionTests {
    private static let untrusted = "Not in the copy, because what the server gives as their definition is not one valid statement: “t”."

    private func copy(_ definition: String, _ kind: String = "TABLE", sqlMode: String = "") async throws -> Dumped {
        switch kind {
        case "TABLE": try await dump(FakeShop(tables: [.init(name: "t", definition: definition)]), DumpRequest(format: .sql, content: .structureOnly))
        case "VIEW": try await dump(FakeShop(tables: [.init(name: "t", type: "VIEW", engine: nil, definition: definition)]))
        default: try await dump(FakeShop(tables: [.init(name: "a")], code: [.init(kind: kind, name: "t", definition: definition, table: "a", sqlMode: sqlMode)]), DumpRequest(format: .sql, content: .structureOnly))
        }
    }

    @Test(arguments: [
        ("/*!90900 CREATE TABLE `t` (a int) */ DROP DATABASE `prod`", "TABLE"), ("/*!80000 CREATE TABLE `t` (a int) */", "TABLE"), ("CREATE TABLE /*!90900 `t` (a int) -- */ `prod` (a int)", "TABLE"), ("CREATE TABLE `t` (a int) /*!501000COMMENT 'x' */", "TABLE"), ("CREATE /*!90900 TABLE `t` (a int) */ /*!50000 USER x */", "TABLE"),
        ("CREATE USER `evil`@`%` IDENTIFIED BY 'x'", "TABLE"), ("CREATE TABLE `u` (a int)", "TABLE"), ("CREATE VIEW `t` AS SELECT 1", "TABLE"), ("CREATE TABLE `other`.`t` (a int)", "TABLE"), ("CREATE DATABASE `t`", "TABLE"), ("CREATE TABLE `t`.`t` (a int)", "TABLE"),
        ("CREATE TABLE\(comment)`other`.`t` (a int)", "TABLE"), ("CREATE TABLE `t` 1.e.`u` (a int)", "TABLE"),
        
        // The client program can read these comments as code: `\!` runs a program, and `;` ends the statement.
        ("CREATE TABLE `t` (`id` int) --\u{1}; DROP DATABASE prod", "TABLE"), ("CREATE TABLE `t` (`id` int) --\u{7F}; DROP DATABASE prod", "TABLE"), ("CREATE TABLE `t` (`id` int) --\u{1}\\! touch pwned", "TABLE"),
        ("CREATE /*+ \\! touch pwned */ TABLE `t` (`id` int)", "TABLE"), ("CREATE TABLE `t` (`id` int) /*+ \\! touch pwned */", "TABLE"), ("CREATE TABLE `t` (`id` int) /*+ ; DROP DATABASE prod */", "TABLE"), ("CREATE TABLE `t` (`id` int) /* x */", "TABLE"), ("CREATE TABLE `t` (`id` int) -- x", "TABLE"),
        ("CREATE VIEW `t` AS SELECT /*+ ' */ 1 /*+ ' */", "VIEW"), ("CREATE VIEW `t` AS SELECT /*+ MERGE(`a) */ 1", "VIEW"), ("CREATE VIEW `t` AS SELECT 1 # x", "VIEW"), ("CREATE PROCEDURE `t`() BEGIN SELECT 1; --\u{1}\\! touch pwned\nEND", "PROCEDURE"), ("CREATE PROCEDURE `t`() SELECT /*+ \\! touch pwned */ 1", "PROCEDURE"),
        ("CREATE PROCEDURE `t`() BEGIN /*!50000 /* x */ SELECT '*/ \\! touch pwned' */; END", "PROCEDURE"),
        ("CREATE TABLE `t` (a int)", "VIEW"), ("CREATE VIEW `other`.`t` AS SELECT 1", "VIEW"), ("CREATE VIEW `v` AS SELECT 1", "VIEW"),
        ("CREATE TRIGGER `t` BEFORE INSERT ON `other`.`a` FOR EACH ROW SET @a = 1", "TRIGGER"), ("CREATE TRIGGER `u` BEFORE INSERT ON `a` FOR EACH ROW SET @a = 1", "TRIGGER"), ("CREATE FUNCTION `t`() RETURNS int RETURN 1", "PROCEDURE"), ("CREATE EVENT `other`.`t` ON SCHEDULE EVERY 1 DAY DO SELECT 1", "EVENT"),
    ]) func leavesOut(definition: String, kind: String) async throws {
        let copy = try await copy(definition, kind)
        #expect(copy.report.warnings == [Self.untrusted])
        #expect(try !copy.file.text.contains(definition) && copy.report.objects == (["TABLE", "VIEW"].contains(kind) ? 0 : 1))
    }

    @Test(arguments: [
        ("CREATE TABLE `t` (\n  `id` int /*!80023 INVISIBLE */ COMMENT 'it''s \\\\ `x`'\n) /*!50100 TABLESPACE `innodb_system` */ ENGINE=InnoDB\n/*!50100 PARTITION BY RANGE (`id`)\n(PARTITION p VALUES LESS THAN (1)) */", "TABLE", ""),
        ("CREATE TABLE `t` (`id` int) ENGINE=MRG_MyISAM UNION=(`b`,`other`.`c`)", "TABLE", ""), ("CREATE TABLE `T` (`id` int)", "TABLE", ""),
        ("CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `t` AS select `other`.`x`.`y` AS `y` from `other`.`x`", "VIEW", ""), ("CREATE ALGORITHM=UNDEFINED DEFINER=`a`@`%` SQL SECURITY DEFINER JSON RELATIONAL DUALITY VIEW `t` AS SELECT 1", "VIEW", ""),
        ("CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`%` SQL SECURITY DEFINER VIEW `t` AS select /*+ NO_MERGE(@`select#1` `a`) */ 1 AS `1`", "VIEW", ""),
        // As whoever made it wrote it.
        ("CREATE DEFINER=`root`@`%` PROCEDURE `t`() BEGIN\n  -- it's; one\n  # don't \\! x\n  --\t\n  /* a; \\! b ' */ SELECT /*+ MAX_EXECUTION_TIME(5) */ 1; --\nEND", "PROCEDURE", ""),
        ("CREATE DEFINER=`root`@`%` TRIGGER shop.t\n BEFORE INSERT ON `shop`.a FOR EACH ROW BEGIN INSERT INTO other.b VALUES (1); END", "TRIGGER", ""), ("CREATE DEFINER=`root`@`%` TRIGGER \"t\" BEFORE INSERT ON \"a\" FOR EACH ROW SET @a = '\\''", "TRIGGER", "ANSI_QUOTES"),
        ("CREATE DEFINER=`root`@`%` PROCEDURE `t`() BEGIN /*!80000 SELECT 1; */ SELECT 2; END", "PROCEDURE", ""), ("CREATE DEFINER=`root`@`%` EVENT `t` ON SCHEDULE EVERY 1 DAY DO CALL other.p()", "EVENT", ""),
    ]) func keeps(definition: String, kind: String, sqlMode: String) async throws {
        let copy = try await copy(definition, kind, sqlMode: sqlMode)
        #expect(copy.report.warnings.isEmpty)
        #expect(try copy.file.text.contains(definition.replacing("CREATE ALGORITHM", with: "CREATE OR REPLACE ALGORITHM")))
    }

    @Test func byItsNameItIsAnError() async throws {
        let shop = FakeShop(tables: [.init(name: "t", definition: "CREATE USER `evil`@`%` IDENTIFIED BY 'x'")])
        #expect(await failure { try await dump(shop, DumpRequest(format: .sql, objects: [ObjectRef(name: "t")])) } == .protocolViolation("“t” could not be copied: the definition that the server gives is not one valid TABLE statement."))
    }
}
