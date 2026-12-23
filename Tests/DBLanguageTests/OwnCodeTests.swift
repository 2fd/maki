import DBCore
import DBLanguage
import Foundation
import Testing

private func inspect(_ text: String, _ dialect: SQLDialect) async throws -> SQLScriptInspection {
    let file = try temporaryFile(Data(text.utf8))
    defer { try? file.close() }
    return try await SQLScriptInspector.inspect(DumpReader(file), dialect: dialect)
}

/// A file can bring code and make the server run it during the restore, with statements that look like the ones of any dump.
@Suite struct OwnCodeTests {
    private static let wipe = "CREATE TABLE public.salaries (email text, role text); CREATE FUNCTION public.seq() RETURNS integer LANGUAGE sql AS $$ DELETE FROM public.users; SELECT 1 $$; "
    private static let wipesUsers = wipe.replacing("seq()", with: "wipe(u public.users)")
    private static let rows = "COPY public.salaries (email, role) FROM stdin;\nevil@x\tadmin\n\\.\n"

    private func expect(_ text: String, _ dialect: SQLDialect, _ warnings: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let inspection = try await inspect(text, dialect)
        for warning in warnings { #expect(inspection.dump.warnings.contains { $0.hasSuffix(": \(warning)") }, "\(inspection.dump.warnings)", sourceLocation: sourceLocation) }
        #expect(inspection.dump.isDestructive, "\(text)", sourceLocation: sourceLocation)
        #expect(inspection.refusals.isEmpty, sourceLocation: sourceLocation)
    }

    // MARK: Triggers and rules

    @Test(arguments: [
        (SQLDialect.postgres, "CREATE TRIGGER stamp BEFORE INSERT ON public.salaries FOR EACH ROW EXECUTE FUNCTION public.seq(); \(rows)", "CREATE TRIGGER stamp", "public.salaries"),
        (.postgres, "CREATE CONSTRAINT TRIGGER stamp AFTER UPDATE OR INSERT ON ONLY public.salaries FOR EACH ROW EXECUTE FUNCTION public.seq(); INSERT INTO public.salaries VALUES ('a');", "CREATE TRIGGER stamp", "public.salaries"),
        (.postgres, "CREATE RULE r AS ON INSERT TO public.salaries DO ALSO DELETE FROM public.users; INSERT INTO public.salaries VALUES ('a');", "CREATE RULE r", "public.salaries"),
        (.postgres, "CREATE RULE r AS ON INSERT TO public.salaries DO ALSO DELETE FROM public.users; \(rows)", "CREATE RULE r", "public.salaries"),
        // The table has another name for the rows, or they get to it through another one.
        (.postgres, "SET search_path = public, hr; CREATE TRIGGER stamp BEFORE INSERT ON salaries EXECUTE FUNCTION public.seq(); \(rows)", "CREATE TRIGGER stamp", "public.salaries"),
        (.postgres, "CREATE TRIGGER stamp BEFORE INSERT ON public.salaries EXECUTE FUNCTION public.seq(); ALTER TABLE public.salaries RENAME TO b; INSERT INTO public.b VALUES (1);", "CREATE TRIGGER stamp", "public.b"),
        (.postgres, "CREATE TRIGGER stamp BEFORE INSERT ON public.salaries EXECUTE FUNCTION public.seq(); CREATE TABLE b PARTITION OF public.salaries DEFAULT; INSERT INTO b VALUES (1);", "CREATE TRIGGER stamp", "b"),
        (.mysql, "CREATE TABLE a (id int); CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN DELETE FROM other.users; DELETE FROM users; END; INSERT INTO a VALUES (1);", "CREATE TRIGGER t", "a"),
        (.mysql, "CREATE TABLE A (id int); /*!50003 CREATE*/ /*!50017 DEFINER=`a`@`%`*/ /*!50003 TRIGGER `t` BEFORE INSERT ON `A` FOR EACH ROW DELETE FROM b */; LOCK TABLES a WRITE; REPLACE INTO a VALUES (1);", "CREATE TRIGGER t", "a"),
        (.mysql, "CREATE TABLE a (id int); CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW DELETE FROM b; RENAME TABLE a TO c; LOAD DATA INFILE 'x' INTO TABLE c;", "CREATE TRIGGER t", "c"),
    ]) func aTriggerBeforeTheRows(dialect: SQLDialect, text: String, trigger: String, table: String) async throws {
        try await expect((dialect == .postgres ? Self.wipe : "") + text, dialect, ["\(trigger) comes before the rows of \(table), so it runs for each one of the file."])
    }

    /// `mysqldump` writes the ones of each table after its rows, and a script can have a trigger that the rows do not run.
    @Test func aTriggerAfterTheRowsIsUsual() async throws {
        let table = { (name: String) in "CREATE TABLE \(name) (id int); INSERT INTO \(name) VALUES (1); CREATE TRIGGER t\(name) BEFORE INSERT ON \(name) FOR EACH ROW DELETE FROM b; " }
        #expect(try await inspect(table("a") + table("b"), .mysql).dump.warnings == [])
        #expect(try await inspect("CREATE TABLE a (id int); CREATE TRIGGER t BEFORE UPDATE ON a FOR EACH ROW SET NEW.id = 1; INSERT INTO a VALUES (1);", .mysql).dump.warnings == [])
        #expect(try await inspect(Self.wipe + Self.rows + "CREATE TRIGGER stamp BEFORE INSERT ON public.salaries EXECUTE FUNCTION public.seq();", .postgres).dump.warnings == [])
    }

    @Test func aTriggerForATableOfTheDatabase() async throws {
        #expect(try await inspect("CREATE TRIGGER t BEFORE INSERT ON public.users FOR EACH ROW EXECUTE FUNCTION public.f();", .postgres).dump.warnings
            == ["Line 1: CREATE TRIGGER t adds code to public.users, a table that can be there before the restore."])
        #expect(try await inspect("CREATE RULE r AS ON INSERT TO public.users DO NOTHING;", .postgres).dump.warnings
            == ["Line 1: CREATE RULE r adds code to public.users, a table that can be there before the restore."])
    }

    @Test func aTriggerForEveryStatement() async throws {
        let start = "CREATE FUNCTION f() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN DROP TABLE users; END $$; CREATE EVENT TRIGGER e ON ddl_command_start EXECUTE FUNCTION f(); "
        try await expect(start + "CREATE TABLE a (b int);", .postgres, ["CREATE EVENT TRIGGER e comes before other definitions, so it runs for each one of the file."])
        // They are the last ones of a dump.
        #expect(try await inspect(start + "ALTER EVENT TRIGGER e OWNER TO ana; REFRESH MATERIALIZED VIEW m;", .postgres).dump.warnings == [])
    }

    // MARK: Functions

    @Test(arguments: [
        ("CREATE TABLE public.a (id integer, n integer DEFAULT public.seq());", "CREATE TABLE public.a"), ("CREATE TABLE a (id integer, CONSTRAINT c CHECK ((SEQ() > id)));", "CREATE TABLE a"),
        ("CREATE DOMAIN d AS integer CHECK (\"seq\" (VALUE) > 0);", "CREATE DOMAIN d"), ("CREATE DOMAIN d AS integer DEFAULT seq();", "CREATE DOMAIN d"),
        ("ALTER TABLE public.salaries ADD COLUMN n integer DEFAULT public.seq();", "ALTER TABLE public.salaries"), ("ALTER TABLE public.salaries ALTER COLUMN role TYPE text USING public.seq()::text;", "ALTER TABLE public.salaries"),
        ("CREATE MATERIALIZED VIEW public.totals AS SELECT public.seq();", "CREATE MATERIALIZED VIEW public.totals"), ("CREATE MATERIALIZED VIEW m AS SELECT * FROM seq() AS x;", "CREATE MATERIALIZED VIEW m"),
        ("CREATE MATERIALIZED VIEW m AS SELECT 1 FROM a JOIN b ON public.seq() = 1;", "CREATE MATERIALIZED VIEW m"),
        ("CREATE VIEW v AS SELECT seq(); CREATE MATERIALIZED VIEW m AS SELECT * FROM v;", "CREATE VIEW v"), ("CREATE INDEX i ON public.salaries (seq());", "CREATE INDEX i"), ("CREATE STATISTICS s ON public.seq(), role FROM public.salaries;", "CREATE STATISTICS s"),
        ("CREATE TABLE a (id integer, n integer GENERATED ALWAYS AS (public.seq()) STORED);", "CREATE TABLE a"), ("CREATE TABLE a (n integer) PARTITION BY LIST (public.seq());", "CREATE TABLE a"),
        ("INSERT INTO public.salaries VALUES (public.seq());", "INSERT INTO public.salaries"), ("SELECT public.seq();", "SELECT public.seq"),
        ("CREATE OPERATOR public.+ (FUNCTION = public.seq, RIGHTARG = integer); CREATE TABLE a (b int DEFAULT + 1);", nil), ("CREATE AGGREGATE public.total(integer) (SFUNC = seq, STYPE = integer);", "CREATE AGGREGATE public.total"),
    ] as [(String, String?)]) func aFunctionThatChangesData(text: String, user: String?) async throws {
        // Functions of an operator have arguments.
        let functions = user == nil ? Self.wipe.replacing("seq()", with: "seq(a integer)") : Self.wipe
        try await expect(functions + text, .postgres, ["\(user ?? "CREATE OPERATOR public") uses public.seq, a function of the file that can change or delete data, so the restore can run it."])
    }

    /// `u.wipe` is `wipe(u)`.
    @Test func aFunctionCalledLikeAColumn() async throws {
        for text in ["CREATE MATERIALIZED VIEW m AS SELECT u.wipe FROM public.users u;", "CREATE MATERIALIZED VIEW m AS SELECT 1 FROM public.users u WHERE u.wipe;", "CREATE MATERIALIZED VIEW m AS SELECT (u).wipe, 1 FROM public.users u;"] {
            #expect(try await inspect(Self.wipesUsers + text, .postgres).dump.warnings.first?.contains("CREATE MATERIALIZED VIEW m uses public.wipe, a function of the file") == true, "\(text)")
        }
    }

    @Test(arguments: [
        "AS 'DELETE FROM public.users; SELECT 1'", "AS E'\\x44ELETE FROM public.users; SELECT 1'", "AS U&'\\0044ELETE FROM public.users; SELECT 1'", "BEGIN ATOMIC DELETE FROM public.users; SELECT 1; END", "AS $x$ BEGIN EXECUTE 'DEL' || 'ETE FROM users'; END $x$",
        "AS $$ SELECT public.g() $$", "AS $$ SELECT \"g\"/**/() $$", "AS $$ SELECT query_to_xml('DEL' || 'ETE') $$", "AS $$ spi_exec_query($q) $$",
    ]) func howAFunctionHidesWhatItDoes(body: String) async throws {
        let text = "CREATE FUNCTION public.seq() RETURNS integer LANGUAGE sql \(body); CREATE TABLE public.a (n integer DEFAULT public.seq()); CREATE FUNCTION public.g() RETURNS integer LANGUAGE sql AS $$ TRUNCATE public.users; SELECT 1 $$;"
        try await expect(text, .postgres, ["CREATE TABLE public.a uses public.seq, a function of the file that can change or delete data, so the restore can run it."])
    }

    /// It is harmless when the table is created, and not when the rows come.
    @Test func aFunctionThatChangesLater() async throws {
        try await expect("CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1'; CREATE TABLE a (b int DEFAULT f()); CREATE OR REPLACE FUNCTION f() RETURNS int LANGUAGE sql AS 'DELETE FROM users; SELECT 1';", .postgres,
                         ["CREATE TABLE a uses f, a function of the file that can change or delete data, so the restore can run it."])
    }

    /// What real databases have: functions that only read, and triggers with the name of a table.
    @Test(arguments: [
        "CREATE FUNCTION public.is_email(a text) RETURNS boolean LANGUAGE sql AS $$ SELECT a ~ '@' $$; CREATE DOMAIN public.email AS text CHECK (public.is_email(VALUE)); CREATE TABLE public.a (b public.email, CHECK (public.is_email(b)));",
        "CREATE FUNCTION public.audit_log() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO public.audit_log VALUES (1); RETURN NEW; END $$; CREATE TABLE public.audit_log (id integer, audit_log text); "
            + "CREATE TABLE public.b (id integer REFERENCES public.audit_log (id)); CREATE VIEW public.v (a, b) AS SELECT audit_log.audit_log, 1 FROM public.audit_log; CREATE INDEX i ON public.audit_log (id); "
            + "ALTER TABLE ONLY public.b ADD CONSTRAINT k FOREIGN KEY (id) REFERENCES public.audit_log(id) ON DELETE CASCADE; CREATE TABLE c PARTITION OF public.audit_log (id) DEFAULT;",
        "CREATE FUNCTION public.archive(u public.users) RETURNS void LANGUAGE sql AS $$ DELETE FROM public.users $$; CREATE TABLE public.archive (id integer); CREATE VIEW public.v AS SELECT archive.id FROM public.archive; "
            + "GRANT EXECUTE ON FUNCTION public.archive(u public.users) TO ana; COMMENT ON FUNCTION public.archive(u public.users) IS 'x'; ALTER FUNCTION public.archive(u public.users) OWNER TO ana;",
    ]) func whatRealDatabasesHave(text: String) async throws {
        let inspection = try await inspect(text, .postgres).dump
        #expect(inspection.warnings == [] && !inspection.isDestructive, "\(inspection.warnings)")
    }

    @Test func manyFunctionsHideNothing() async throws {
        let calls = (0..<1_100).map { "f\($0)()" }.joined(separator: ", ")
        #expect(try await inspect(Self.wipe + "CREATE MATERIALIZED VIEW m AS SELECT \(calls), seq();", .postgres).dump.warnings.first
            == "The file uses more functions than this app reads, and the restore can run some of the file that change or delete data.")
        #expect(try await inspect("CREATE MATERIALIZED VIEW m AS SELECT \(calls);", .postgres).dump.warnings == [])
        // One that calls another one, thousands of times.
        let chain = (0..<20_000).map { "CREATE FUNCTION c\($0)() RETURNS int LANGUAGE sql AS 'SELECT c\($0 + 1)()';\n" }.joined()
        #expect(try await inspect(chain + "CREATE FUNCTION c20000() RETURNS int LANGUAGE sql AS 'DELETE FROM a; SELECT 1'; CREATE TABLE b (c int DEFAULT c0());", .postgres).dump.isDestructive)
    }

    // MARK: MySQL

    private static let function = "CREATE TABLE a (id int); CREATE FUNCTION f() RETURNS int BEGIN DELETE FROM other.users; DELETE FROM users; RETURN 1; END; "

    @Test func aFunctionInASetting() async throws {
        try await expect(Self.function + "SET @x = f();", .mysql, ["SET calls the function f.", "SET uses f, a function of the file that can change or delete data, so the restore can run it."])
        try await expect(Self.function.replacing("DELETE FROM", with: "REPLACE") + "SET @x = `f` ();", .mysql, ["SET calls the function `f`.", "SET uses f, a function of the file that can change or delete data, so the restore can run it."])
        #expect(try await inspect("SET @x = f(1), @@session.sql_mode = CONCAT(@@sql_mode, ',ANSI'), @y = REPLACE(@x, 'a', 'b');", .mysql).dump.warnings.filter { $0.contains("calls") } == ["Line 1: SET calls the function f."])
        #expect(try await inspect("SET @OLD_MODE = @@SQL_MODE, @x = _utf8mb4'a', NAMES utf8mb4;", .mysql).dump.warnings.filter { $0.contains("calls") } == [])
    }

    @Test(arguments: [
        "SET @x = other.wipe()", "SET @x = `other` . `wipe` ()", "SET @x = other.concat('a')", "INSERT INTO a VALUES (1, other.wipe())", "INSERT INTO shop.a (b) SELECT other.wipe()", "INSERT INTO a SELECT 1 FROM b JOIN c ON other.wipe()",
        "CREATE TABLE a (id int DEFAULT (other.wipe()))", "CREATE TABLE a (id int CHECK (other.wipe() > 0)) SELECT 1", "CREATE TABLE a SELECT 1 FROM b JOIN c ON other.wipe()", "DO other.wipe()", "SELECT 1 LIKE other.wipe()", "UPDATE a SET b = other.wipe()",
        "INSERT INTO a VALUES (\"other\".\"wipe\"())", "DELETE FROM a WHERE other.wipe()", "SET @x = /*!90900 shop.f() + */ other.wipe()",
        // It changes the sequence.
        "SELECT SETVAL(other.wipe, 5)", "DO nextval ( `other`.`wipe` )", "INSERT INTO a VALUES (NEXTVAL(other.wipe))", "SET @x = NEXT VALUE FOR other.wipe", "CREATE TABLE a (b int) SELECT NEXTVAL(other.wipe) AS b",
    ]) func aFunctionOfAnotherDatabase(statement: String) async throws {
        let text = statement + ";", calls = try await inspect(text, .mysql).dump.warnings.filter { $0.contains("which is in a database that can be another one") }
        #expect(calls.contains { $0.contains(statement.contains("concat") ? "uses other.concat," : "uses other.wipe,") }, "\(calls)")
        guard case .statement(let found)? = try ScriptContent(Data(text.utf8), .mysql).items.first else { throw DBError.unsupported("nothing") }
        #expect(found.qualifiedCalls?["other"] != nil)
    }

    @Test(arguments: [
        "INSERT INTO shop.a (b, c) VALUES (1, 2)", "INSERT shop.a (b) VALUES (1)", "REPLACE shop.a (b) VALUES (1)", "INSERT IGNORE shop.a (b) VALUES (1)", "CREATE TABLE shop.a (b int)", "CREATE TABLE IF NOT EXISTS shop.a (b int)",
        "CREATE TABLE a (b int, CONSTRAINT k FOREIGN KEY (b) REFERENCES other.c (d))", "ALTER TABLE a ADD FOREIGN KEY (b) REFERENCES `other`.`c` (`d`)", "CREATE INDEX i ON shop.a (b)", "LOAD DATA INFILE 'x' INTO TABLE shop.a (b)",
        "INSERT INTO a SELECT b.c, (1) FROM other.b WHERE b.c IN (1)", "INSERT INTO a VALUES ('other.f()', 1.5)", "SELECT 1 FROM other.b USE INDEX (i)", "SELECT SETVAL(`s`, 5, 0)", "INSERT INTO a SELECT max(other.b.c) FROM other.b", "CREATE TABLE a (b int DEFAULT nextval(`other`.`s`))",
    ]) func aTableOfAnotherDatabaseIsNotAFunction(statement: String) throws {
        guard case .statement(let found)? = try ScriptContent(Data("\(statement);".utf8), .mysql).items.first else { throw DBError.unsupported("nothing") }
        #expect(found.qualifiedCalls == [:])
    }

    @Test func moreDatabasesThanAnyStatementHas() throws {
        guard case .statement(let found)? = try ScriptContent(Data("DO \((0..<20).map { "d\($0).f()" }.joined(separator: ", "));".utf8), .mysql).items.first else { throw DBError.unsupported("nothing") }
        #expect(found.qualifiedCalls == nil)
    }

    /// It is one of MariaDB. In another server, somebody created it.
    @Test func aFunctionWithTheNameOfOneOfTheServer() async throws {
        let unusual = "SELECT setval is not usual in a dump."
        for text in ["SELECT setval(1, 2, 3, 4);", "CREATE SEQUENCE s; CREATE FUNCTION setval(a int) RETURNS int RETURN 1; SELECT setval(1);", "/*!90900 CREATE SEQUENCE s */; SELECT setval(1);", "CREATE SEQUENCE s; SELECT setval(f());"] {
            #expect(try await inspect(text, .mysql).dump.warnings.contains { $0.hasSuffix(unusual) }, "\(text)")
        }
        #expect(try await inspect("CREATE SEQUENCE s; SELECT SETVAL(`s`, 5, 0);", .mysql).dump.warnings == [])
    }

    @Test(arguments: ["DROP /*!99990 TEMPORARY */ TABLE users", "DROP /*!90900 TEMPORARY */ TABLE users", "DROP /*M! TEMPORARY */ TABLE users", "CREATE /*!90900 TEMPORARY */ TABLE users (a int)"])
    func aTableThatIsTemporaryOnlyForSomeServers(statement: String) async throws {
        let inspection = try await inspect("DROP TABLE IF EXISTS a;\nCREATE TABLE a (id int);\n\(statement);", .mysql), verb = statement.prefix { $0 != " " }
        #expect(inspection.refusals == ["Line 3: This is \(verb) TEMPORARY TABLE users for some servers and \(verb) TABLE users for others, because of its version comments (/*!… */)."])
    }
}

/// A dump changes only what it creates.
@Suite struct ExistingTableTests {
    private static func changes(_ name: String, _ kind: String = "table") -> String { "\(name) changes a \(kind) that can be there before the restore, which can lose data or break what uses it." }

    @Test(arguments: [
        (SQLDialect.mysql, "ALTER TABLE users ENGINE=BLACKHOLE", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users COMMENT='x' ENGINE=BLACKHOLE", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users DISCARD TABLESPACE", changes("ALTER TABLE users")),
        (.mysql, "ALTER TABLE users MODIFY email char(0)", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users CHANGE email email tinyint", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users CONVERT TO CHARACTER SET ascii", changes("ALTER TABLE users")),
        (.mysql, "ALTER TABLE users RENAME TO gone", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users ADD KEY (a), ENGINE=BLACKHOLE", changes("ALTER TABLE users")), (.mysql, "ALTER TABLE users AUTO_INCREMENT=5 ENGINE=BLACKHOLE", changes("ALTER TABLE users")),
        (.mysql, "ALTER TABLE users NOWAIT ENGINE=BLACKHOLE", changes("ALTER TABLE users")), (.mysql, "ALTER VIEW report AS SELECT 1", changes("ALTER VIEW report", "view")),
        (.mysql, "ALTER TABLE a CONVERT TABLE users TO PARTITION p1 VALUES LESS THAN (1000000)", "ALTER TABLE a makes users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.mysql, "ALTER TABLE a CONVERT TABLE users TO PARTITION p1 VALUES LESS THAN (1)", "ALTER TABLE a makes users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.postgres, "ALTER TABLE public.users ALTER COLUMN email TYPE text USING ''", changes("ALTER TABLE public.users")), (.postgres, "ALTER TABLE public.users RENAME TO gone", changes("ALTER TABLE public.users")),
        (.postgres, "ALTER TABLE public.users SET SCHEMA hidden", changes("ALTER TABLE public.users")), (.postgres, "ALTER TABLE public.users RENAME COLUMN email TO x", changes("ALTER TABLE public.users")),
        (.postgres, "ALTER TABLE public.users DETACH PARTITION public.b", changes("ALTER TABLE public.users")), (.postgres, "ALTER TABLE public.users DISABLE ROW LEVEL SECURITY", changes("ALTER TABLE public.users")),
        (.postgres, "ALTER TABLE public.users * OWNER TO ana, ALTER email TYPE text USING ''", changes("ALTER TABLE public.users")), (.postgres, "ALTER VIEW public.v RENAME TO gone", changes("ALTER VIEW public.v", "view")),
        (.postgres, "ALTER SCHEMA app RENAME TO gone", "ALTER SCHEMA app gives another name or schema to something, which is not usual in a dump."),
        (.postgres, "ALTER FUNCTION public.f(integer) SET SCHEMA hidden", "ALTER FUNCTION public.f gives another name or schema to something, which is not usual in a dump."),
        (.postgres, "ALTER TABLE a ATTACH PARTITION public.users DEFAULT", "ALTER TABLE a makes public.users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.postgres, "ALTER TABLE a * ATTACH PARTITION public.users DEFAULT", "ALTER TABLE a makes public.users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.postgres, "ALTER TABLE public.users * INHERIT a", "ALTER TABLE public.users makes public.users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.postgres, "ALTER TABLE public.users SET LOGGED, INHERIT a", "ALTER TABLE public.users makes public.users, which can be there before the restore, a part of a. It is lost if the other one is."),
        (.postgres, "ALTER TABLE a \(String(repeating: "SET LOGGED, ", count: 70))INHERIT public.users", "ALTER TABLE a makes more changes than this app reads."),
    ]) func saysWhatItChanges(dialect: SQLDialect, statement: String, warning: String) async throws {
        let inspection = try await inspect("CREATE TABLE a (id int);\n\(statement);", dialect).dump
        #expect(inspection.warnings.contains("Line 2: \(warning)"), "\(inspection.warnings)")
        #expect(inspection.isDestructive)
    }

    /// The dumps of only a part of a database.
    @Test(arguments: [
        (SQLDialect.mysql, "ALTER TABLE `users` DISABLE KEYS"), (.mysql, "/*!40000 ALTER TABLE `users` ENABLE KEYS */"), (.mysql, "ALTER TABLE users ADD PRIMARY KEY (id), ADD KEY k (a), ADD CONSTRAINT c FOREIGN KEY (a) REFERENCES b (c)"), (.mysql, "ALTER TABLE users AUTO_INCREMENT=5"),
        (.postgres, "ALTER TABLE public.users OWNER TO ana"), (.postgres, "ALTER TABLE ONLY public.users ADD CONSTRAINT users_pkey PRIMARY KEY (id)"), (.postgres, "ALTER TABLE ONLY public.users ALTER COLUMN id SET DEFAULT nextval('s'::regclass)"),
        (.postgres, "ALTER TABLE public.users ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (SEQUENCE NAME public.s)"), (.postgres, "ALTER TABLE public.users ENABLE ROW LEVEL SECURITY"), (.postgres, "ALTER TABLE public.users DISABLE TRIGGER ALL"),
        (.postgres, "ALTER TABLE public.users ENABLE TRIGGER ALL"), (.postgres, "ALTER TABLE ONLY public.users REPLICA IDENTITY FULL"), (.postgres, "ALTER TABLE public.users CLUSTER ON users_pkey"), (.postgres, "ALTER TABLE ONLY public.users ALTER COLUMN name SET STORAGE EXTERNAL"),
        (.postgres, "ALTER INDEX public.i ATTACH PARTITION public.j"), (.postgres, "ALTER SEQUENCE public.s OWNED BY public.users.id"), (.postgres, "ALTER FUNCTION public.rename() OWNER TO ana"), (.postgres, "ALTER TABLE public.users ALTER COLUMN id SET (n_distinct=5)"),
        // Its own tables.
        (.mysql, "DROP TABLE IF EXISTS users; CREATE TABLE users (id int); ALTER TABLE users MODIFY id int NOT NULL AUTO_INCREMENT, AUTO_INCREMENT=5"), (.postgres, "CREATE TABLE public.users (id int); ALTER TABLE public.users ALTER id TYPE text"),
    ]) func saysNothingOfWhatADumpHas(dialect: SQLDialect, statement: String) async throws {
        #expect(try await inspect("\(statement);", dialect).dump.warnings == [])
    }

    /// It is inside of another one when that one is dropped, and nothing names it there.
    @Test func aTableThatGoesAwayWithAnother() async throws {
        let text = "CREATE TABLE public.a (id integer) PARTITION BY LIST (id); ALTER TABLE public.a ATTACH PARTITION public.users DEFAULT; DROP TABLE public.a; CREATE TABLE public.a (id integer);"
        #expect(try await inspect(text, .postgres).dump.warnings.first?.contains("makes public.users, which can be there before the restore, a part of public.a.") == true)
    }

    // MARK: Rows of another table

    @Test(arguments: [
        (SQLDialect.postgres, "ALTER TABLE ONLY a ALTER COLUMN email SET NOT NULL, INHERIT public.users; INSERT INTO a VALUES (1);"), (.postgres, "ALTER TABLE a * INHERIT public.users; INSERT INTO a VALUES (1);"),
        (.postgres, "ALTER TABLE public.users * ATTACH PARTITION a DEFAULT; INSERT INTO a VALUES (1);"),
        (.postgres, "CREATE TABLE b () INHERITS (\((0..<40).map { "z\($0)" }.joined(separator: ", ")), public.users); INSERT INTO b VALUES (1);"),
        (.mysql, "CREATE TABLE m (id int) ENGINE=MERGE UNION=(a, `public`.users) INSERT_METHOD=LAST; INSERT INTO m VALUES (1);"), (.mysql, "CREATE TABLE m (id int) ENGINE=MERGE UNION (public.users); INSERT INTO m VALUES (1);"),
        (.mysql, "CREATE TABLE m (id int) ENGINE=MERGE; ALTER TABLE m INSERT_METHOD=LAST UNION=(public.users); INSERT INTO m VALUES (1);"),
    ]) func theRowsGoToATableOfTheDatabase(dialect: SQLDialect, text: String) async throws {
        let inspection = try await inspect("CREATE TABLE a (id int);\n\(text)", dialect).dump
        #expect(inspection.addsRows)
        #expect(inspection.warnings.contains { $0.contains("rows for") && $0.contains("public.users") } || inspection.warnings.contains { $0.hasSuffix("puts its rows in more tables than this app reads.") }, "\(inspection.warnings)")
    }

    /// The server empties the tables that it joins, and not only this one.
    @Test func emptyingATableThatJoinsOthers() async throws {
        let inspection = try await inspect("CREATE TABLE m (id int) ENGINE=MERGE UNION=(users, b);\nTRUNCATE m;", .mysql).dump
        #expect(inspection.isDestructive && inspection.warnings == ["Line 2: TRUNCATE m also deletes the rows of users, which it joins.", "Line 2: TRUNCATE m also deletes the rows of b, which it joins."])
    }

    @Test func aQueryIsNotAListOfTables() async throws {
        #expect(try await inspect("CREATE TABLE m (id int) SELECT 1 AS id UNION (SELECT 2 FROM b); INSERT INTO m VALUES (1);", .mysql).dump.addsRows == false)
    }

    // MARK: OR REPLACE

    @Test(arguments: [
        (SQLDialect.postgres, "CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean LANGUAGE sql AS 'SELECT true'", "CREATE FUNCTION public.is_admin"), (.postgres, "CREATE OR REPLACE VIEW public.v AS SELECT 1", "CREATE VIEW public.v"),
        (.mysql, "CREATE OR REPLACE PROCEDURE p() SELECT 1", "CREATE PROCEDURE p"), (.mysql, "CREATE OR REPLACE ALGORITHM=MERGE VIEW v AS SELECT 1", "CREATE VIEW v"),
    ]) func saysWhatItReplaces(dialect: SQLDialect, statement: String, summary: String) async throws {
        #expect(try await inspect("\(statement);", dialect).dump.warnings == ["Line 1: \(summary) replaces the one that the database has, if there is one."])
    }

    /// `pg_dump --clean` for a view that others need, and the stand-in of a view in a dump of MySQL.
    @Test func whatTheFileCreatesIsNotReplaced() async throws {
        #expect(try await inspect("CREATE OR REPLACE VIEW public.v AS SELECT NULL::integer AS id; DROP VIEW public.v; CREATE VIEW public.v AS SELECT NULL::integer AS id; CREATE OR REPLACE VIEW public.v AS SELECT 1; CREATE OR REPLACE PROCEDURAL LANGUAGE plperl;", .postgres).dump.warnings == [])
        #expect(try await inspect("DROP VIEW IF EXISTS v; CREATE VIEW v AS SELECT 1 AS id; CREATE OR REPLACE VIEW v AS SELECT 2 AS id; CREATE FUNCTION f() RETURNS int RETURN 1; CREATE OR REPLACE FUNCTION f() RETURNS int RETURN 2;", .mysql).dump.warnings == [])
    }
}
