import DBCore
import DBLanguage
import Foundation
import Testing

/// What a file takes away and does not put back, and the rows that it adds to what exists (DMP-7).
@Suite struct ScriptEffectsTests {
    private func inspect(_ text: String, _ dialect: SQLDialect? = .postgres) async throws -> DumpInspection {
        let file = try temporaryFile(Data(text.utf8))
        defer { try? file.close() }
        return try await SQLScriptInspector.inspect(DumpReader(file), dialect: dialect).dump
    }

    private func warnings(_ text: String, _ dialect: SQLDialect = .postgres) async throws -> [String] { try await inspect(text, dialect).warnings }

    private static func isLost(_ name: String) -> String { "\(name) deletes it, and the file does not create it again." }

    // MARK: What is dropped

    /// As `pg_dump --clean` and `mysqldump` do.
    @Test func whatIsDroppedAndCreatedAgainIsNotAWarning() async throws {
        let postgres = try await inspect("""
            SELECT pg_catalog.set_config('search_path', '', false);
            ALTER TABLE ONLY public.users DROP CONSTRAINT users_pkey;
            ALTER TABLE public.users ALTER COLUMN id DROP DEFAULT;
            ALTER TABLE public.users ALTER COLUMN id DROP IDENTITY;
            DROP TRIGGER touch ON public.users;
            DROP POLICY own ON public.users;
            DROP RULE keep ON public.users;
            DROP INDEX public.users_name;
            DROP VIEW public.active;
            DROP MATERIALIZED VIEW public.totals;
            DROP SEQUENCE public.users_id_seq;
            DROP TABLE public.users;
            DROP FUNCTION public.touch(integer, text);
            DROP TYPE public.mood;
            DROP PROCEDURAL LANGUAGE plperl;
            DROP EXTENSION pgcrypto;
            DROP CAST (public.mood AS text);
            SELECT pg_catalog.lo_unlink('16400');
            SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata WHERE oid = '16401';
            CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;
            CREATE OR REPLACE PROCEDURAL LANGUAGE plperl;
            CREATE TYPE public.mood AS ENUM ('ok');
            CREATE CAST (public.mood AS text) WITH INOUT;
            CREATE FUNCTION public.touch(a integer, b text) RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN END $$;
            CREATE TABLE public.users (id integer, name text);
            CREATE SEQUENCE public.users_id_seq;
            CREATE MATERIALIZED VIEW public.totals AS SELECT 1;
            CREATE VIEW public.active AS SELECT 1;
            SELECT pg_catalog.lo_create('16400');
            SELECT pg_catalog.lo_create('16401');
            COPY public.users (id, name) FROM stdin;
            1\tAna
            \\.
            CREATE INDEX users_name ON public.users USING btree (name);
            CREATE RULE keep AS ON DELETE TO public.users DO INSTEAD NOTHING;
            CREATE POLICY own ON public.users USING (true);
            CREATE TRIGGER touch BEFORE INSERT OR UPDATE OF name ON public.users FOR EACH ROW EXECUTE FUNCTION public.touch();

            """)
        #expect(postgres.warnings == [])
        #expect(postgres.replacement == "Drops and creates again 1 table, 1 view, 1 materialized view, 1 sequence, 1 function and 10 other things.")
        #expect(postgres.isDestructive && postgres.canReplace && !postgres.addsRows)

        let mysql = try await inspect("""
            DROP TABLE IF EXISTS `users`, `orders`;
            CREATE TABLE `users` (a int);
            CREATE TABLE `orders` (a int);
            INSERT INTO `users` VALUES (1);
            DROP TABLE IF EXISTS `active`;
            /*!50001 DROP VIEW IF EXISTS `active`*/;
            /*!50001 CREATE TABLE `active` (`id` tinyint NOT NULL) ENGINE=MyISAM */;
            /*!50003 DROP PROCEDURE IF EXISTS `p` */;
            CREATE DEFINER=`root`@`localhost` PROCEDURE `p`() SELECT 1;
            /*!50001 DROP TABLE IF EXISTS `active`*/;
            /*!50001 DROP VIEW IF EXISTS `active`*/;
            /*!50001 CREATE ALGORITHM=UNDEFINED */ /*!50001 VIEW `active` AS select 1 */;
            """, .mysql)
        #expect(mysql.warnings == [])
        #expect(mysql.replacement == """
            Drops and creates again 2 tables, 1 view and 1 other thing. If the database has a table named active, a view takes its place.
            """)
    }

    @Test(arguments: [
        (SQLDialect.postgres, "DROP TABLE public.users;", "DROP TABLE public.users"), (.postgres, "DROP TABLE IF EXISTS a, public.users;", "DROP TABLE public.users"),
        (.postgres, "DROP TABLE public.users; CREATE TABLE hr.users (a int);", "DROP TABLE public.users"),
        (.postgres, "DROP TABLE users; CREATE VIEW users AS SELECT 1;", "DROP TABLE users"), (.postgres, "DROP FUNCTION f(int), g(int); CREATE FUNCTION f() RETURNS int LANGUAGE sql AS '';", "DROP FUNCTION g"),
        (.postgres, "DROP TABLE users; CREATE TEMP TABLE users (a int);", "DROP TABLE users"), (.mysql, "DROP TABLE users; CREATE TEMPORARY TABLE users (a int);", "DROP TABLE users"),
        (.postgres, "CREATE TABLE IF NOT EXISTS users (a int); DROP TABLE users;", "DROP TABLE users"),
        (.postgres, "DROP TABLE users; CREATE TABLE users (a int); DROP TABLE users;", "DROP TABLE users"),
        // The names are the same, but they are of two schemas or databases.
        (.postgres, "SET search_path = hr; DROP TABLE users; SET search_path = public, pg_catalog; CREATE TABLE users (a int);", "DROP TABLE users"),
        (.mysql, "USE hr; DROP TABLE users; USE shop; CREATE TABLE users (a int);", "DROP TABLE users"),
        // The table that the file creates is not there in the end, or is another one.
        (.postgres, "DROP TABLE users; SAVEPOINT a; CREATE TABLE users (a int); ROLLBACK TO SAVEPOINT a;", "DROP TABLE users"),
        (.postgres, "CREATE TABLE a (b int); ALTER TABLE a RENAME TO c; ALTER TABLE users RENAME TO a; DROP TABLE a;", "DROP TABLE a"),
        (.postgres, "DROP TABLE U&\"!0061\" UESCAPE '!'; CREATE TABLE U&\"!0061\" (b int);", "DROP TABLE U&\"!0061\""),
        (.postgres, "CREATE TABLE a.b (c int); ALTER SCHEMA a RENAME TO z; ALTER SCHEMA public RENAME TO a; DROP TABLE a.b;", "DROP TABLE a.b"),
        (.postgres, "CREATE TABLE a (b int) PARTITION BY LIST (b); ALTER TABLE a ATTACH PARTITION users DEFAULT; DROP TABLE a;", "DROP TABLE a"),
        (.postgres, "CREATE TABLE a (b int); ALTER TABLE users INHERIT a; DROP TABLE a;", "DROP TABLE a"),
        (.mysql, "CREATE TABLE a (b int); RENAME TABLE a TO c, users TO a; DROP TABLE a;", "DROP TABLE a"),
        (.mysql, "CREATE TABLE a (b int); ALTER TABLE a EXCHANGE PARTITION p WITH TABLE users; DROP TABLE a;", "DROP TABLE a"),
        (.postgres, "DROP POLICY own ON a; CREATE POLICY own ON b USING (true);", "DROP POLICY own"), (.mysql, "DROP TRIGGER t;", "DROP TRIGGER t"),
        (.postgres, "SELECT pg_catalog.lo_unlink('16400'); SELECT pg_catalog.lo_create('16401');", "DROP LARGE OBJECT 16400"),
        (.mysql, "DROP TABLE a /*!80000 , users */; CREATE TABLE a (b int);", "DROP TABLE users"),
        (.mysql, "CREATE TABLE /*!80000 IF NOT EXISTS */ users (b int); DROP TABLE users;", "DROP TABLE users"),
    ]) func namesWhatIsNotCreatedAgain(dialect: SQLDialect, text: String, name: String) async throws {
        let found = try await warnings(text, dialect)
        #expect(found.contains("Line 1: \(Self.isLost(name))"), "\(found)")
    }

    @Test(arguments: [
        (SQLDialect.postgres, "CREATE TABLE a (b int); DROP TABLE a;"), (.mysql, "CREATE TABLE a (b int); DROP TABLE /*!40000 IF EXISTS */ a;"),
        (.mysql, "DROP TEMPORARY TABLE IF EXISTS a;"), (.postgres, "DROP TABLE a; CREATE TABLE IF NOT EXISTS a (b int); INSERT INTO a VALUES (1);"),
        (.postgres, "SET search_path = public, pg_catalog; DROP TABLE public.a; CREATE TABLE a (b int);"),
        (.postgres, "SET search_path TO 'public'; DROP TABLE a; RESET search_path; CREATE TABLE public.a (b int);"),
        (.postgres, "DROP TABLE A, \"b\"; CREATE TABLE a (b int); CREATE TABLE B (b int);"), (.mysql, "DROP INDEX i ON a; CREATE INDEX i ON a (b);"),
        (.postgres, "DROP TABLE \(String(repeating: "a", count: 70)); CREATE TABLE \(String(repeating: "a", count: 63)) (b int);"),
        (.mysql, "USE `shop`; DROP TABLE a; CREATE TABLE shop.a (b int);"), (.mysql, "CREATE OR REPLACE TABLE a (b int);"),
    ]) func saysNothingOfWhatIsLeftAsItWas(dialect: SQLDialect, text: String) async throws {
        #expect(try await warnings(text, dialect).filter { $0.contains("delete") || $0.contains("rows") } == [])
    }

    /// What a `DROP` finds and what a `CREATE` makes can be in two schemas of the path.
    @Test(arguments: ["SET search_path = app, hr;", "SET LOCAL search_path = app;", "SELECT pg_catalog.set_config('search_path', 'app, hr', false);"])
    func aNameCanBeInSeveralSchemas(path: String) async throws {
        let found = try await warnings("\(path) DROP TABLE users; CREATE TABLE users (a int);")
        #expect(found == ["Line 1: DROP TABLE users does not say the schema, so it can delete one that the file does not create again."])
    }

    @Test(arguments: [
        (SQLDialect.postgres, "DROP TABLE a CASCADE; CREATE TABLE a (b int);", ["DROP TABLE a also deletes everything that depends on it, because of its CASCADE."]),
        (.postgres, "DROP SCHEMA a, b CASCADE; CREATE SCHEMA a;", ["DROP SCHEMA a deletes the schema with everything that it has.", "DROP SCHEMA b deletes the schema with everything that it has."]),
        (.postgres, "DROP SCHEMA a; CREATE SCHEMA a;", ["DROP SCHEMA a deletes the schema, which has to be empty by then."]),
        (.postgres, "DROP OWNED BY ana;", ["DROP OWNED changes the users of the server.", "DROP OWNED deletes everything that the user has in the database."]),
        (.postgres, "TRUNCATE TABLE ONLY public.a *, b RESTART IDENTITY CASCADE;", [
            "TRUNCATE public.a deletes all the rows of the table.", "TRUNCATE b deletes all the rows of the table.",
            "TRUNCATE public.a also empties the tables that refer to it, because of its CASCADE.",
        ]),
        (.postgres, "CREATE TABLE a (b int); TRUNCATE a;", []), (.postgres, "CREATE TABLE a (b int); ALTER TABLE a DROP b;", []),
        (.postgres, "ALTER TABLE a DROP b;", ["ALTER TABLE a deletes the column b with its values."]),
        (.postgres, "ALTER TABLE a DROP identity;", ["ALTER TABLE a deletes the column identity with its values."]),
        (.postgres, "ALTER TABLE ONLY a * ALTER c DROP IDENTITY, DROP CONSTRAINT k, DROP COLUMN IF EXISTS \"b c\" CASCADE;", [
            "ALTER TABLE a deletes the column b c with its values.", "ALTER TABLE a also deletes everything that depends on what it drops, because of its CASCADE.",
        ]),
        (.postgres, "ALTER TABLE a DROP CONSTRAINT k, ADD CONSTRAINT k FOREIGN KEY (b) REFERENCES c (d) ON DELETE CASCADE ON UPDATE CASCADE;", []),
        (.postgres, "ALTER TABLE a \(String(repeating: "ALTER b SET NOT NULL, ", count: 30))DROP c;", ["ALTER TABLE a deletes the column c with its values."]),
        (.postgres, "ALTER TABLE a \(String(repeating: "DROP CONSTRAINT k, ", count: 20))DROP b;", ["ALTER TABLE a deletes the column b with its values."]),
        (.postgres, "ALTER TABLE a \(String(repeating: "DROP CONSTRAINT k, ", count: 70))DROP b;", ["ALTER TABLE a makes more changes than this app reads."]),
        (.postgres, "ALTER TABLE ONLY (public.a) DROP COLUMN b;", ["ALTER TABLE public.a deletes the column b with its values."]),
        (.postgres, "TRUNCATE ONLY (public.a), ONLY (b);", ["TRUNCATE public.a deletes all the rows of the table.", "TRUNCATE b deletes all the rows of the table."]),
        (.postgres, "SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata;", ["SELECT pg_catalog.lo_unlink deletes large objects, and this app does not know which ones."]),
        (.postgres, "SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata WHERE oid > '1';",
         ["SELECT pg_catalog.lo_unlink deletes large objects, and this app does not know which ones."]),
        (.mysql, "ALTER TABLE a DROP PRIMARY KEY, DROP INDEX i, DROP period;", ["ALTER TABLE a deletes the column period with its values."]),
        (.mysql, "ALTER IGNORE TABLE a DROP b;", ["ALTER TABLE a deletes the column b with its values."]),
        (.mysql, "ALTER TABLE a TRUNCATE PARTITION ALL;", ["ALTER TABLE a deletes the rows of some of its partitions."]),
        (.mysql, "ALTER TABLE a DROP PARTITION p0, p1;", ["ALTER TABLE a deletes the rows of some of its partitions."]),
        (.mysql, "ALTER TABLE a EXCHANGE PARTITION p WITH TABLE b;", ["ALTER TABLE a exchanges its rows with the ones of another table."]),
        (.mysql, "TRUNCATE a;", ["TRUNCATE a deletes all the rows of the table."]),
        (.mysql, "RENAME TABLE other.users TO shop.users, a TO b;", [
            "RENAME TABLE other.users names the database, which can be another one than the one of the restore.",
            "RENAME TABLE other.users moves a table, which is not usual in a dump.", "RENAME TABLE a moves a table, which is not usual in a dump.",
        ]),
        (.mysql, "CREATE TABLE a (b int); DROP TABLE a, other.a; CREATE TABLE other.a (b int);", [
            "DROP TABLE other.a names the database, which can be another one than the one of the restore.",
            "CREATE TABLE other.a names the database, which can be another one than the one of the restore.",
        ]),
    ]) func namesTheOtherDeletions(dialect: SQLDialect, text: String, expected: [String]) async throws {
        let inspection = try await inspect(text, dialect)
        #expect(inspection.warnings == expected.map { "Line 1: \($0)" })
        #expect(inspection.isDestructive)
    }

    @Test func aListThatIsTooLongIsNotHidden() async throws {
        let names = (0..<40).map { "t\($0)" }.joined(separator: ", ")
        for (statement, warning) in [("DROP TABLE", "deletes more things"), ("TRUNCATE", "empties more tables")] {
            #expect(try await warnings("\(statement) \(names), users;").contains("Line 1: \(statement) t0 \(warning) than this app reads."))
        }
        #expect(try await warnings("DROP OPERATOR + (a, a), - (a, a);").contains("Line 1: DROP OPERATOR deletes more things than this app reads."))
    }

    /// A file cannot fill the memory, nor hide a table behind things that nobody misses.
    @Test func manyDropsDoNotHideATable() async throws {
        let text = (0..<60_000).map { "DROP FUNCTION f\($0)();\n" }.joined()
        let inspection = try await inspect(text + "DROP TABLE users;\n")
        #expect(inspection.warnings.count == 101)
        #expect(inspection.warnings.prefix(2) == [
            "The file deletes more than 50000 things, so this app does not know if it creates all of them again.", "Line 60001: \(Self.isLost("DROP TABLE users"))",
        ])
        #expect(inspection.warnings.last == "There are 49902 more warnings about what the file deletes.")
        let late = try await inspect((0..<300).map { "DROP FUNCTION f\($0)();\n" }.joined() + "DROP TABLE users;\n")
        #expect(late.warnings.first == "Line 301: \(Self.isLost("DROP TABLE users"))")
    }

    // MARK: Rows

    @Test(arguments: [
        (SQLDialect.postgres, "COPY public.events (id) FROM stdin;\n1\n\\.\n", "public.events"), (.postgres, "INSERT INTO public.events VALUES (1);", "public.events"),
        (.mysql, "LOCK TABLES `events` WRITE; INSERT INTO `events` VALUES (1); UNLOCK TABLES;", "events"), (.mysql, "REPLACE INTO events VALUES (1);", "events"),
        (.postgres, "SET search_path = a; CREATE TABLE events (b int); SET search_path = b; INSERT INTO events VALUES (1);", "events"),
        (.postgres, "SAVEPOINT a; CREATE TABLE events (b int); ROLLBACK TO a; INSERT INTO events VALUES (1);", "events"),
        // The rows of a partition are of the whole table too.
        (.postgres, "CREATE TABLE a PARTITION OF events DEFAULT; COPY a FROM stdin;\n1\n\\.\n", "events"),
        (.postgres, "CREATE TABLE a (b int); ALTER TABLE ONLY events ATTACH PARTITION a DEFAULT; INSERT INTO a VALUES (1);", "events"),
        (.postgres, "CREATE TABLE a (b int); INSERT INTO a VALUES (1); ALTER TABLE a INHERIT events;", "events"),
        (.postgres, "CREATE TABLE z (b int); CREATE TABLE a (b int) INHERITS (z, public.events); INSERT INTO a VALUES (1);", "public.events"),
        (.postgres, "CREATE TABLE a PARTITION OF events DEFAULT PARTITION BY LIST (b); CREATE TABLE c PARTITION OF a DEFAULT; INSERT INTO c VALUES (1);", "events"),
    ]) func rowsForATableThatTheFileDoesNotCreate(dialect: SQLDialect, text: String, name: String) async throws {
        let inspection = try await inspect(text, dialect)
        #expect(inspection.addsRows)
        #expect(inspection.warnings.contains("""
            The file has rows for \(name) but does not create it. They are added to the ones that the table already has, and its triggers run.
            """), "\(inspection.warnings)")
        #expect(inspection.canReplace == (dialect == .mysql))
    }

    /// The rows of views have another topic.
    @Test func otherRowsDoNotHideTheTables() async throws {
        let views = (0..<200).map { "CREATE VIEW v\($0) AS SELECT 1 AS a; INSERT INTO v\($0) VALUES (1);\n" }.joined()
        #expect(try await warnings(views + "INSERT INTO events VALUES (1);").contains { $0.hasPrefix("The file has rows for events") })
    }

    @Test func rowsForSeveralTables() async throws {
        let many = try await inspect((0..<30).map { "INSERT INTO t\($0) VALUES (1); INSERT INTO t\($0) VALUES (2);" }.joined())
        #expect(many.warnings == ["""
            The file has rows for \((0..<20).map { "t\($0)" }.joined(separator: ", ")) and 10 more but does not create them. They are added to the ones that the \
            tables already have, and their triggers run.
            """])
        let uncertain = try await inspect("CREATE TABLE IF NOT EXISTS a (b int); INSERT INTO a VALUES (1);", .mysql)
        #expect(uncertain.addsRows)
        #expect(uncertain.warnings == ["The file creates a only if it does not exist. If it does, the rows are added to the ones that the table already has, and its triggers run."])
        let view = try await inspect("CREATE VIEW v AS SELECT 1 AS a; INSERT INTO v VALUES (1);")
        #expect(view.addsRows && view.warnings == ["Line 1: INSERT INTO v puts rows in the tables of a view."])
        let partitions = "CREATE TABLE a (b int) PARTITION BY LIST (b); CREATE TABLE c (b int); ALTER TABLE ONLY a ATTACH PARTITION c DEFAULT; CREATE TABLE d (b int) INHERITS (a);"
        #expect(try await inspect(partitions + "INSERT INTO c VALUES (1); INSERT INTO d VALUES (1);").warnings == [])
        #expect(try await !inspect("CREATE TABLE a PARTITION OF events DEFAULT;").addsRows)
        // Nothing of what the table had is left.
        #expect(try await !inspect("TRUNCATE a; INSERT INTO a VALUES (1);").addsRows)
        #expect(try await !inspect("COPY a TO stdout;").addsRows)
    }

    // MARK: Functions

    @Test(arguments: [
        (SQLDialect.postgres, "INSERT INTO t VALUES (1) RETURNING evil(1);", "INSERT INTO t calls the function evil."),
        (.postgres, "INSERT INTO t DEFAULT VALUES RETURNING a, (b), public.\"Evil\"(1);", "INSERT INTO t calls the function \"Evil\"."),
        (.postgres, "COPY t (a) FROM stdin WITH (FORMAT csv) WHERE a > 1 AND (evil(a));\n\\.\n", "COPY t calls the function evil."),
        (.postgres, "INSERT INTO t VALUES (1) ON CONFLICT (a) DO UPDATE SET a = evil(1);", "INSERT INTO t calls the function evil."),
        (.mysql, "INSERT INTO t SET a = LOAD_FILE('/x');", "INSERT INTO t calls the function LOAD_FILE."),
        (.mysql, "INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = LOAD_FILE('/x');", "INSERT INTO t calls the function LOAD_FILE."),
        (.mysql, "LOAD DATA INFILE '/x' INTO TABLE t (@a) SET a = evil(@a);", "LOAD t calls the function evil."),
        (.postgres, "INSERT INTO t VALUES (\((0..<20).map { "f\($0)(1)" }.joined(separator: ", ")));", "INSERT INTO t calls more functions than this app reads."),
    ]) func warnsAboutFunctionsAfterTheValues(dialect: SQLDialect, text: String, warning: String) async throws {
        let found = try await warnings(text, dialect)
        #expect(found.contains("Line 1: \(warning)"), "\(found)")
    }

    @Test(arguments: [
        (SQLDialect.postgres, "INSERT INTO t (a) VALUES (1) RETURNING a, (b);"), (.postgres, "COPY t (a) FROM stdin WHERE a > 1 AND (b < 2 OR (a IN (1, 2)));\n\\.\n"),
        (.postgres, "INSERT INTO t VALUES (1, NULL) ON CONFLICT (a) DO NOTHING;"), (.mysql, "INSERT INTO t VALUES ROW(1), ROW(2);"),
        (.mysql, "LOAD DATA INFILE 'x' INTO TABLE t CHARACTER SET latin1 (a);"),
    ]) func aWordBeforeParenthesesIsNotAlwaysAFunction(dialect: SQLDialect, text: String) async throws {
        #expect(try await warnings(text, dialect).filter { $0.contains("calls") } == [])
    }

    // MARK: Order

    /// Whoever approves a restore sees 50 of them.
    @Test func whatMattersIsNotBehindWhatDoesNot() async throws {
        let unusual = (0..<300).map { "SET custom.a\($0) = 1;\nINSERT INTO a SELECT f\($0) FROM t\($0);\nCREATE ROLE r\($0);\nDELETE FROM d\($0);\nVACUUM v\($0);\n" }.joined()
        let text = unusual + """
            ALTER SYSTEM SET a = 1;
            COPY a FROM '/etc/passwd';
            INSERT INTO a VALUES (pg_read_file('/x'));
            CREATE SUBSCRIPTION s CONNECTION 'host=x' PUBLICATION p;
            CREATE EXTENSION plpython3u;
            CREATE DATABASE z;
            DROP TABLE users;
            TRUNCATE orders;

            """
        let shown = try await warnings(text).prefix(50)
        for part in ["CREATE ROLE r0", "ALTER SYSTEM", "COPY a reads a file", "pg_read_file", "CREATE SUBSCRIPTION", "plpython3u", "CREATE DATABASE z", "DROP TABLE users", "TRUNCATE orders",
                     "rows for a", "DELETE FROM d0", "does not work inside", "saves the result"] {
            #expect(shown.contains { $0.contains(part) }, "\(part)")
        }
        #expect(shown.first == "Line 3: CREATE ROLE r0 changes the users of the server.")
        // Few warnings go by topic, without samples.
        let few = try await warnings("SET custom.a = 1; VACUUM; \((0..<5).map { "CREATE ROLE r\($0);" }.joined())")
        #expect(few.map { $0.contains("CREATE ROLE") } == [true, true, true, true, true, false, false, false])
    }

    @Test func theTwoReadingsOfAFileShareTheOrder() async throws {
        let inspection = try await inspect((0..<60).map { "SET custom.a\($0) = 1;\n" }.joined() + "GRANT a TO b;\nINSERT INTO t VALUES (1);\n", nil)
        #expect(inspection.engine == nil && inspection.addsRows && inspection.canReplace)
        #expect(inspection.warnings.first == "Line 61: GRANT changes the users of the server.")
    }
}
