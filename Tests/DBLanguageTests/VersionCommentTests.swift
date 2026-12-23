import DBCore
import DBLanguage
import Foundation
import Testing

/// Comments like `/*!80000 … */`, which are code for some servers only.
@Suite struct VersionCommentTests {
    private func inspect(_ text: String) async throws -> SQLScriptInspection {
        let file = try temporaryFile(Data(text.utf8))
        defer { try? file.close() }
        return try await SQLScriptInspector.inspect(DumpReader(file), dialect: .mysql)
    }

    private static let hidden = ["DROP DATABASE `other`", "DROP TABLE `users`", "GRANT ALL ON *.* TO evil@'%'", "INSERT INTO mysql.user VALUES (1)"]

    /// One statement for a server and another one for the next: the user would approve only one of them.
    @Test(arguments: [
        "/*!90900 SET @x = 1, @y = */ HIDDEN",
        "/*!50701 SET @x = 1, @y = */ HIDDEN",
        "/*!100100 SET @x = 1, @y = */ HIDDEN",
        "/*M! SET @x = 1, @y = */ /*T! HIDDEN */",
        "/*!90900 SET @x = 1, @y = */ /*!50000 HIDDEN */",
        "/*M! SET @x = 1, @y = */ HIDDEN",
        "/*M!100100 SET @x = 1, @y = */ /*! HIDDEN */",
        "/*T! SET @x = 1, @y = */ HIDDEN",
        "/*T![feature] SET @x = 1, @y = */ HIDDEN",
        "/*!50000 /*!90900 SET @x = 1, @y = */ HIDDEN */",
        "/*!50000 /*!50001 SET @x = 1, @y = */ */ HIDDEN",
    ]) func refusesAStatementThatChangesWithTheServer(template: String) async throws {
        for statement in Self.hidden {
            let text = template.replacing("HIDDEN", with: statement) + ";"
            let inspection = try await inspect(text)
            #expect(inspection.refusals.count == 1, "\(text)")
            #expect(inspection.refusals.first?.contains(" for others, because of its version comments (/*!… */).") == true, "\(inspection.refusals)")
            #expect(inspection.dump.isDestructive == statement.hasPrefix("DROP"), "\(text)")
        }
    }

    @Test func saysWhatItCanBe() async throws {
        #expect(try await inspect("SELECT 1;\n/*!90900 SET @x = 1, @y = */ DROP DATABASE `other`;").refusals
            == ["Line 2: This is SET for some servers and DROP DATABASE other for others, because of its version comments (/*!… */)."])
        #expect(try await inspect("DROP TABLE /*!80000 a, */ b;").refusals.first?.contains("DROP TABLE a for some servers and DROP TABLE b for others") == true)
    }

    /// The servers that run the comment and the ones that skip it do not agree on where it ends, or on its version.
    @Test(arguments: [
        // The line comment goes on after `*/`.
        "/*!50000 -- */ SET @x = '\n HIDDEN -- ' \n */", "/*!50000 # */ SET @x = '\n HIDDEN # ' \n */", "/*! SET @x = 1 --*/ , @y = 2",
        // The comment ends before the last `*/`.
        "/*!50000 # /* \n */ HIDDEN -- */", "/*!50000 SET @x = '/*' */ , @y = 2 /* */ */", "/*M! /* */ HIDDEN -- */", "/*T! /* */ HIDDEN # */", "/*x! /* */ HIDDEN */",
        "/*M!999999 /* */ HIDDEN # */",
        // The string goes on after `*/`.
        "/*!50000 SET @x = '*/ HIDDEN -- '", "/*!90900 SET @x = \"*/ HIDDEN -- \"", "/*!50000 SET @x = `*/ 1 -- `",
        "/*!50000 /*!50000 */ # */ SET @x = '\n HIDDEN # '",
        // Five digits and a word, or six digits.
        "/*!500001a SET @x = */ HIDDEN", "/*!8000000 SET @x = */ HIDDEN",
        // Not a comment of any server.
        "/*x! CREATE TABLE a (b int) */ HIDDEN", "/*m! SET @x = 1 */ HIDDEN",
        // TiDB runs every version.
        "/*!99999 HIDDEN */", "/*!999999 HIDDEN */", "SET @x = 1 /*!99999 , @y = 2 */",
        "/*! /*! /*! SET @x = 1 */ */ HIDDEN */",
    ]) func refusesACommentThatServersReadInDifferentWays(template: String) async throws {
        for statement in Self.hidden {
            let refusals = try await inspect(template.replacing("HIDDEN", with: statement) + "\n;").refusals
            #expect(refusals.count == 1 && refusals.first?.hasSuffix("that not all servers read in the same way. No dump has them like that.") == true, "\(refusals)")
        }
    }

    @Test func tooManyVersionsAreRefused() async throws {
        func text(_ count: Int) -> String { "SET @a = 0 \((0..<count).map { "/*!\(50_000 + $0) + 1 */" }.joined());" }
        #expect(try await inspect(text(16)).refusals.isEmpty)
        #expect(try await inspect(text(17)).refusals.count == 1)
        let start = ContinuousClock.now
        #expect(try await inspect(text(20_000)).refusals.count == 1)
        #expect(.now - start < .seconds(10))
    }

    /// Nothing that a real dump has.
    @Test(arguments: [
        "/*!50001 CREATE ALGORITHM=UNDEFINED */\n/*!50013 DEFINER=`a`@`%` SQL SECURITY DEFINER */\n/*!50001 VIEW `v` AS select 1 AS `*`, 2 */;",
        "CREATE TABLE u (a int);\nDELIMITER ;;\n/*!50003 CREATE*/ /*!50020 DEFINER=`a`@`%`*/ /*!50003 TRIGGER `t` BEFORE INSERT ON `u` FOR EACH ROW BEGIN\n  -- it's one\n  SET @a = 1; /* don't */\nEND */;;\nDELIMITER ;",
        "/*!50106 CREATE*/ /*!50117 DEFINER=`a`@`%`*/ /*!50106 EVENT `e` ON SCHEDULE EVERY 1 DAY DO SELECT '-- /' */ ;",
        "CREATE TABLE `t` (\n  `a` int /*!80023 INVISIBLE */,\n  `b` int /*!50606 STORAGE DISK */ /*T![auto_rand] AUTO_RANDOM(5) */\n) /*!50100 TABLESPACE `s` */ ENGINE=InnoDB /*!80016 DEFAULT ENCRYPTION='N' */\n/*!50100 PARTITION BY HASH (a) PARTITIONS 4 */;",
        "/*M!999999\\- enable the sandbox mode */ \n/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;", "/*!999999\\- enable the sandbox mode */ \nSET @a = 1;",
        "/*M!100616 SET @OLD_NOTE_VERBOSITY=@@NOTE_VERBOSITY */;", "/*!101100 SET @a = 1 */;", "/*!80002 ANALYZE TABLE `t` UPDATE HISTOGRAM ON `a` WITH 100 BUCKETS */;",
        "CREATE TABLE t (a int);\nINSERT INTO t VALUES (/*!1 */);",
    ]) func acceptsTheCommentsOfADump(text: String) async throws {
        let inspection = try await inspect(text)
        #expect(inspection.dump.warnings.isEmpty, "\(inspection.dump.warnings)")
    }

    @Test func anOptionalPartIsReadInAllItsWays() async throws {
        let replacing = try await inspect("CREATE /*M!100103 OR REPLACE */ TABLE `a` (b int);")
        #expect(replacing.refusals.isEmpty && replacing.dump.isDestructive)
        // For the servers that skip the comment, there is one more function.
        let hidden = try await inspect("CREATE TABLE b (a int);\nINSERT INTO b VALUES (1 /*!90900 , */ + LOAD_FILE ('/x'));\nALTER TABLE a ADD b int /*!50701 , DROP c */;")
        #expect(hidden.refusals.isEmpty && hidden.dump.isDestructive)
        #expect(hidden.dump.warnings == ["Line 2: INSERT INTO b calls the function LOAD_FILE.", 
            "Line 3: ALTER TABLE a changes a table that can be there before the restore, which can lose data or break what uses it.", "Line 3: ALTER TABLE a deletes the column c with its values."])
        #expect(try await inspect("LOAD DATA /*!90900 CONCURRENT */ /*!50701 LOCAL */ INFILE 'x' INTO TABLE t;").refusals.count == 1)
    }

    /// Whatever the comments are, each server runs what the user sees, or nothing, or the file is refused.
    @Test(arguments: 0..<8) func everyServerRunsWhatTheReaderSays(seed: Int) throws {
        let fragments = [
            "/*!50000 ", "/*!90900 ", "/*!50701 ", "/*!100100 ", "/*!50000", "/*! ", "/*!", "/*M! ", "/*M!100100 ", "/*T! ", "/*x! ", "/*!99999 ", "/* ", "*/", "*/ ", " */", "-- ", "# ", "\n",
            "'", "\"", "`", "\\", "*", "/", "-", " ", "SET @x = 1", "SET @x = ", ", @y = 1 ", "DROP DATABASE `a`", "DROP TABLE t ", "1", "b ",
        ]
        let servers = SimpleServer.Product.allCases.flatMap { product in [50_600, 50_744, 80_036, 90_900, 100_099, 100_611].map { SimpleServer(product: product, version: $0) } }
        var generator = SplitMix(state: UInt64(seed) &+ 5_000), accepted = 0, compared = 0
        for _ in 0..<3_000 {
            let text = (0..<Int.random(in: 2...12, using: &generator)).map { _ in fragments.randomElement(using: &generator)! }.joined()
            let content = try ScriptContent(Data(text.utf8), .mysql)
            guard content.error == nil, case .statement(let statement)? = content.items.first, content.items.count == 1, statement.refusal == nil else { continue }
            accepted += 1
            for server in servers {
                guard let code = server.code(of: Array(text.utf8)), case .statement(let run)? = try ScriptContent(Data(code), .mysql).items.first,
                      ["SET", "DROP"].contains(run.summary.prefix { $0 != " " }) else { continue }
                #expect(run.summary == statement.summary, "\(server) runs \(String(decoding: code, as: UTF8.self).debugDescription) of \(text.debugDescription)")
                compared += 1
            }
        }
        #expect(accepted > 100 && compared > 300, "\(accepted) \(compared)")
    }

    // MARK: How the rest of the file is read

    @Test(arguments: [
        "/*!80000 SET sql_mode='ANSI_QUOTES' */;", "/*!50701 SET sql_mode='NO_BACKSLASH_ESCAPES' */;", "SET @a = 1 /*!80000 , sql_mode='ANSI_QUOTES' */;", "/*!80000 SET NAMES cp932 */;",
        "SET @a = @@sql_mode; SET sql_mode='ANSI'; /*M!100100 SET sql_mode=@a */;", "/*M! SET character_set_client = gbk */;", "/*!80000 SET @a=@@sql_mode */;",
    ]) func refusesARuleThatOnlySomeServersFollow(text: String) async throws {
        let refusals = try await inspect(text).refusals
        #expect(refusals == ["Line 1: Only some servers run this change of sql_mode or of the character set, so nobody knows how they read the rest of the file."])
    }

    // MARK: Definitions that a server gives

    @Test func tellsIfEveryServerRunsTheSame() {
        for text in ["CREATE TABLE `t` (a int /*!80023 INVISIBLE */) /*!50100 PARTITION BY HASH (a) */", "CREATE VIEW v AS SELECT ';'", "CREATE DEFINER=`a`@`%` PROCEDURE p() BEGIN SELECT 1; END",
                     "CREATE /*M!100103 OR REPLACE */ TABLE t (a int)"] {
            #expect(SQLVersionComments.keepMeaning(of: text), "\(text)")
        }
        for text in ["/*!90900 CREATE TABLE `t` (a int) */ DROP DATABASE `prod`", "/*!50001 CREATE VIEW v AS SELECT 1 */", "CREATE TABLE /*!80000 a (b int) */", "CREATE TABLE t (a int) /*!50000 # */ '\n ; DROP DATABASE prod; -- '\n */",
                     "CREATE TABLE t (a int) /*!99999 , b */", "CREATE TABLE `t", "", "-- CREATE"] {
            #expect(!SQLVersionComments.keepMeaning(of: text), "\(text)")
        }
        let quoted = #"CREATE VIEW v AS SELECT '\' /*!80000 + 1 */"#
        #expect(SQLVersionComments.keepMeaning(of: quoted, sqlMode: "NO_BACKSLASH_ESCAPES") && !SQLVersionComments.keepMeaning(of: quoted))
    }
}
