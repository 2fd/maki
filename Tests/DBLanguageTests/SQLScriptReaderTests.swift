import DBCore
import DBLanguage
import Foundation
import Testing

@Suite struct SQLScriptReaderTests {
    @Test func readsWhatPgDumpWrites() throws {
        let script = #"""
            --
            -- PostgreSQL database dump
            --

            \restrict k3y

            SET standard_conforming_strings = on;

            --
            -- Name: f(); Type: FUNCTION; Schema: public; Owner: -
            --

            CREATE FUNCTION public.f(begin date) RETURNS integer
                LANGUAGE plpgsql
                AS $_$ BEGIN; RETURN 'a;b'; END; $_$;

            COPY public.users (id, "from") FROM stdin;
            1	\N
            \N	a;b'c
            \.


            CREATE INDEX i ON public.users USING btree (id);
            \unrestrict k3y

            """#
        #expect(try read(script, .postgres) == [
            .command("\\restrict"),
            .statement("SET standard_conforming_strings = on"),
            .statement("CREATE FUNCTION public.f(begin date) RETURNS integer\n    LANGUAGE plpgsql\n    AS $_$ BEGIN; RETURN 'a;b'; END; $_$"),
            .copy("COPY public.users (id, \"from\") FROM stdin"), .data("1\t\\N\n\\N\ta;b'c\n"), .end,
            .statement("CREATE INDEX i ON public.users USING btree (id)"),
            .command("\\unrestrict"),
        ])
    }

    @Test func readsWhatMysqldumpWrites() throws {
        let script = #"""
            -- MySQL dump 10.13  Distrib 8.0.33
            /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
            DROP TABLE IF EXISTS `a;b`;
            INSERT INTO `a;b` VALUES (1,'it\'s; \\'),(2,"x;"); # done;
            DELIMITER ;;
            /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN
              SET @a = 1; -- one;
            END */;;
            DELIMITER ;
            UNLOCK TABLES;

            """#
        #expect(try read(script, .mysql) == [
            .statement("/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */"),
            .statement("DROP TABLE IF EXISTS `a;b`"),
            .statement(#"INSERT INTO `a;b` VALUES (1,'it\'s; \\'),(2,"x;")"#),
            .command("DELIMITER"),
            .statement("""
                /*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN
                  SET @a = 1; -- one;
                END */
                """),
            .command("DELIMITER"),
            .statement("UNLOCK TABLES"),
        ])
    }

    @Test func givesTheOffsetAndLineOfTheCode() throws {
        let script = "\u{FEFF}-- one\r\nSELECT 1;\r\n\r\n/* é\n */ SELECT\n 'é' ;\nCOPY t FROM stdin;\na\nb\n\\.\n\\q\n  SELECT 3"
        let content = try ScriptContent(Data(script.utf8), .postgres)
        let bytes = Array(script.utf8)
        var lines: [Int] = []
        for item in content.items {
            switch item {
            case .statement(let statement), .copy(let statement):
                lines.append(statement.line)
                #expect(bytes[Int(statement.offset)...].starts(with: statement.bytes))
                #expect(statement.isTerminated == (statement.line != 12))
            case .clientCommand(let command):
                lines.append(command.line)
                #expect(bytes[Int(command.offset)...].starts(with: command.name.utf8))
            case .copyData, .copyEnd: break
            }
        }
        #expect(lines == [2, 5, 7, 11, 12])
        #expect(content.items.count == 7)
    }

    // MARK: Rules that the file changes

    @Test func followsStandardConformingStrings() throws {
        let hidden = #"SELECT '\'; DROP TABLE t; --';"#
        func statements(after setting: String) throws -> Int { try read(setting + hidden, .postgres).count }
        #expect(try statements(after: "") == 2)
        for value in ["off", "OFF", "'off'", "\"off\"", "of", "false", "'f'", "no", "0"] {
            #expect(try statements(after: "SET standard_conforming_strings = \(value);") == 2, "\(value)")
            #expect(try statements(after: "set local STANDARD_conforming_strings to \(value);") == 2, "\(value)")
        }
        #expect(try read("SET standard_conforming_strings = off;" + hidden, .postgres).last == .statement(#"SELECT '\'; DROP TABLE t; --'"#))
        for value in ["on", "'on'", "true", "1", "DEFAULT"] {
            #expect(try statements(after: "SET standard_conforming_strings = off; SET standard_conforming_strings = \(value);") == 4, "\(value)")
        }
        #expect(try statements(after: "SET standard_conforming_strings = off; RESET ALL;") == 4)
        #expect(try statements(after: "SET other = off;") == 3)
    }

    @Test func followsSQLMode() throws {
        #expect(try read(#"SET sql_mode='NO_BACKSLASH_ESCAPES'; SELECT '\'; SELECT 2;"#, .mysql).count == 3)
        #expect(try read(#"SET @@session.sql_mode := "ansi_quotes" ; SELECT "\"; SELECT 2;"#, .mysql).count == 3)
        #expect(try read(#"/*!50003 SET SESSION sql_mode='ANSI' */; SELECT "\"; SELECT 2;"#, .mysql).count == 3)
        // The mode of new sessions, or a variable of the user.
        #expect(try read(#"SET GLOBAL sql_mode='ANSI', @sql_mode='ANSI'; SELECT "\"; SELECT 2;";"#, .mysql).count == 2)
        // The way of mysqldump: keep the mode, change it, put it back.
        #expect(try read(#"SET @saved = @@sql_mode; SET sql_mode='NO_BACKSLASH_ESCAPES'; SELECT '\'; SET sql_mode=@SAVED; SELECT '\';';"#, .mysql) == [
            .statement("SET @saved = @@sql_mode"), .statement("SET sql_mode='NO_BACKSLASH_ESCAPES'"), .statement(#"SELECT '\'"#),
            .statement("SET sql_mode=@SAVED"), .statement(#"SELECT '\';'"#),
        ])
    }

    @Test func followsDelimiters() throws {
        #expect(try read("DELIMITER //\nSELECT 1; SELECT 2//SELECT 3//\n\tdelimiter $$ junk\r\nBEGIN END$$SELECT a$$b$$", .mysql) == [
            .command("DELIMITER"), .statement("SELECT 1; SELECT 2"), .statement("SELECT 3"),
            .command("DELIMITER"), .statement("BEGIN END"), .statement("SELECT a"), .statement("b"),
        ])
        // Only at the start of a line: here it changes nothing, so a restore must not go on.
        #expect(try read("DELIMITER $$\nSELECT 1$$DELIMITER ;\nSELECT 2;", .mysql) == [
            .command("DELIMITER"), .statement("SELECT 1"), .refused("DELIMITER"), .statement("SELECT 2;"),
        ])
        #expect(try read("DELIMITER $$\nSELECT @a$$SELECT @@b$$SELECT 1$$SELECT 0x4$$SELECT x$$", .mysql).dropFirst() == [
            .statement("SELECT @a"), .statement("SELECT @@b"), .statement("SELECT 1"), .statement("SELECT 0x4"), .statement("SELECT x"),
        ])
        #expect(try read("DELIMITER ;;\nSELECT 'a;;b', `a;;b`, @`a;;b` /* ;; */ -- ;;\n;;", .mysql).dropFirst() == [
            .statement("SELECT 'a;;b', `a;;b`, @`a;;b` /* ;; */ -- ;;"),
        ])
        // Postgres has no such command.
        #expect(try read("DELIMITER ;\nSELECT 1;", .postgres) == [.statement("DELIMITER"), .statement("SELECT 1")])
    }

    // MARK: COPY

    @Test(arguments: [
        ("COPY t FROM stdin;\n\\.\n", [Piece.copy("COPY t FROM stdin"), .end]),
        ("COPY t FROM stdin;\r\na\r\n\\.\r\nSELECT 1", [.copy("COPY t FROM stdin"), .data("a\r\n"), .end, .statement("SELECT 1")]),
        ("COPY t FROM stdin; \t\n;'$$/*\n\\.\nSELECT 1", [.copy("COPY t FROM stdin"), .data(";'$$/*\n"), .end, .statement("SELECT 1")]),
        ("COPY t FROM stdin;\n\\.a\n\\\\.\n \\.\na\\.\n\\.", [.copy("COPY t FROM stdin"), .data("\\.a\n\\\\.\n \\.\na\\.\n"), .end]),
        ("COPY t FROM stdin;\n\n\n\\.\r", [.copy("COPY t FROM stdin"), .data("\n\n"), .end]),
        ("copy \"stdin\" /* ; */ (\"from\", b)\nfrom STDOUT with (format csv);\na\n\\.\n",
         [.copy("copy \"stdin\" /* ; */ (\"from\", b)\nfrom STDOUT with (format csv)"), .data("a\n"), .end]),
        ("COPY BINARY s.t FROM stdin;\nx\n\\.\n", [.copy("COPY BINARY s.t FROM stdin"), .data("x\n"), .end]),
        // These read nothing from the client.
        ("COPY t TO stdin;\n\\.\n", [.statement("COPY t TO stdin"), .command("\\.")]),
        ("COPY t FROM 'stdin';\nSELECT 1", [.statement("COPY t FROM 'stdin'"), .statement("SELECT 1")]),
        ("COPY (SELECT a FROM stdin) TO 'x';\nSELECT 1", [.statement("COPY (SELECT a FROM stdin) TO 'x'"), .statement("SELECT 1")]),
        ("EXPLAIN COPY t FROM stdin;\nSELECT 1", [.statement("EXPLAIN COPY t FROM stdin"), .statement("SELECT 1")]),
        ("SELECT copy FROM stdin;\nSELECT 1", [.statement("SELECT copy FROM stdin"), .statement("SELECT 1")]),
    ]) func findsTheDataOfCopy(text: String, expected: [Piece]) throws {
        for chunkSize in [1, 3, 1 << 18] { #expect(try read(text, .postgres, chunkSize: chunkSize) == expected) }
    }

    @Test func mysqlHasNoCopy() throws {
        #expect(try read("COPY t FROM stdin;\nSELECT 1;", .mysql) == [.statement("COPY t FROM stdin"), .statement("SELECT 1")])
    }

    @Test func keepsTheBytesOfCopy() throws {
        let data = Data((0...255).map { $0 == 0x0A ? 0x0B : UInt8($0) }) + Data("\n\u{FEFF}é\n".utf8)
        let content = try ScriptContent(Data("COPY t FROM stdin;\n".utf8) + data + Data("\\.\n".utf8), .postgres, chunkSize: 7)
        #expect(content.items.dropFirst().first == .copyData(data))
        #expect(content.error == nil)
    }

    @Test func piecesOfCopyAreSmall() throws {
        let bytes = Data("COPY t FROM stdin;\n".utf8) + Data(repeating: 0x61, count: 100_000) + Data("\n\\.\n".utf8)
        try withFile(bytes) { input in
            var script = try SQLScriptReader(input, dialect: .postgres, chunkSize: 1_000)
            var total = 0
            while let item = try script.next() {
                guard case .copyData(let data) = item else { continue }
                #expect(!data.isEmpty && data.count < 1_004)
                total += data.count
            }
            #expect(total == 100_001)
        }
    }

    // MARK: Statements

    private func firstStatement(_ content: ScriptContent) throws -> SQLScriptStatement {
        guard case .statement(let statement) = try #require(content.items.first) else { throw DBError.unsupported("It is not a statement.") }
        return statement
    }

    @Test func givesTheRawBytesOfAStatementThatIsNotText() throws {
        let bytes = Data("INSERT INTO t VALUES (\n_binary '".utf8) + [0xFF, 0xD8, 0x00, 0x5C, 0x27, 0x3B] + Data("');".utf8)
        for chunkSize in [1, 1 << 18] {
            let content = try ScriptContent(bytes, .mysql, chunkSize: chunkSize)
            let statement = try firstStatement(content)
            #expect(content.items.count == 1)
            #expect(statement.bytes == bytes.dropLast())
            #expect(throws: DBError.file("Line 2 has text that is not UTF-8.")) { _ = try statement.text() }
        }
    }

    @Test(arguments: [
        (SQLDialect.postgres, "CREATE TABLE IF NOT EXISTS public.\"A b\" (id int)", "CREATE TABLE public.A b", "public.A b" as String?),
        (.postgres, "create unlogged table T (id int)", "CREATE TABLE t", "t"),
        (.postgres, "CREATE MATERIALIZED VIEW v AS SELECT 'secret'", "CREATE MATERIALIZED VIEW v", "v"),
        (.postgres, "CREATE UNIQUE INDEX CONCURRENTLY i ON t (a)", "CREATE INDEX i", nil),
        (.postgres, "INSERT INTO public.users VALUES ('secret')", "INSERT INTO public.users", "public.users"),
        (.postgres, "ALTER TABLE ONLY public.users ADD x int", "ALTER TABLE public.users", nil),
        (.postgres, "COMMENT ON COLUMN public.users.id IS 'secret'", "COMMENT ON COLUMN public.users.id", nil),
        (.postgres, "SELECT pg_catalog.setval('secret', 1)", "SELECT pg_catalog.setval", nil),
        (.postgres, "SELECT secret FROM t", "SELECT", nil),
        (.postgres, "'secret'", "A statement", nil),
        (.mysql, "/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER `t` BEFORE INSERT ON a FOR EACH ROW SET @a=1 */", "CREATE TRIGGER t", nil),
        (.mysql, "/*!50001 CREATE ALGORITHM=UNDEFINED DEFINER=CURRENT_USER() SQL SECURITY DEFINER VIEW `v` AS select 1 */", "CREATE VIEW v", "v"),
        (.mysql, "INSERT IGNORE INTO `a``b` (x) VALUES (1)", "INSERT INTO a`b", "a`b"),
        (.mysql, "LOAD DATA INFILE 'secret' REPLACE INTO TABLE shop.t", "LOAD shop.t", "shop.t"),
        (.mysql, "SET PASSWORD = 'secret'", "SET", nil),
    ]) func describesAStatement(dialect: SQLDialect, text: String, summary: String, relation: String?) throws {
        let statement = try firstStatement(ScriptContent(Data(text.utf8), dialect))
        #expect(statement.summary == summary)
        #expect(statement.relation == relation)
        #expect(try statement.text() == text)
    }
}
