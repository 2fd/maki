@testable import DBPostgres
import DBCore
import Foundation
import Testing

extension RestoreGate {
    /// - Parameters:
    ///   - script: What the archive has besides rows.
    ///   - tables: The ones with rows that it does not create: `public users`.
    init(_ script: String, tables: [String]) throws {
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), file = try TemporaryFile(in: folder)
        try file.replaceContents(with: Data(script.utf8))
        let statements = try file.read(ArchiveStatements.init), alone = tables.map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
        self = try RestoreGate(statements: statements, tables: statements.newTables.union(alone.map { TableName(schema: $0[0], name: $0[1]) }), folder: folder)
    }

    static func rules(_ script: String, tables: [String] = [], missingSettings: Set<String> = []) throws -> ToolRequests.RestoreRules {
        .init(missingSettings: missingSettings, gate: try RestoreGate(script, tables: tables))
    }
}

/// What of the messages of `pg_restore` can reach the server.
@Suite struct RestoreGateTests {
    /// The effect of the last one, in a transaction.
    private func check(_ query: String, _ script: String = "", tables: [String] = ["public users"], reading: RestoreGate.Reading = .init()) throws -> RestoreGate.Effect {
        var gate = try RestoreGate(script, tables: tables)
        #expect(try gate.check(Data("BEGIN".utf8), .init()) == .work)
        return try gate.check(Data(query.utf8), reading)
    }

    private func refusal(_ query: String, _ script: String = "", tables: [String] = ["public users"], reading: RestoreGate.Reading = .init()) -> String? {
        do {
            _ = try check(query, script, tables: tables, reading: reading)
            return nil
        } catch {
            return (error as? DBError)?.localizedDescription ?? "\(error)"
        }
    }

    // MARK: What the archive has

    @Test func onlyWhatTheInspectionReadCanRun() throws {
        let script = "-- a comment\nCREATE TABLE public.users (id integer);\n\nALTER TABLE public.users OWNER TO ana;\n"
        #expect(try check("CREATE TABLE public.users (id integer);\n\n\n", script) == .work)
        #expect(try check("-- another\nALTER TABLE public.users OWNER TO ana;\nCREATE TABLE public.users (id integer)", script) == .work)
        #expect(refusal("CREATE TABLE public.users (id  integer);", script) == "The archive has CREATE TABLE public.users among the rows of its tables. That is not allowed in a restore.")
        #expect(refusal("CREATE TABLE public.users (id integer); DROP TABLE public.payments;", script)?.contains("DROP TABLE public.payments") == true)
        #expect(refusal("DO $$ anything $$;", script)?.contains("has DO among the rows") == true)
        #expect(refusal("\\! touch x", script)?.contains("a command for psql") == true)
        #expect(refusal("SELECT 'without end", script)?.contains("cannot read") == true)
    }

    @Test(arguments: ["-- Completed on 2026-01-01\n\n", "\n\n", "--\n-- PostgreSQL database dump complete\n--\n\n", "/* x */ ;"]) func commentsDoNothing(text: String) throws {
        #expect(try check(text) == .nothing)
        var gate = try RestoreGate("", tables: [])
        #expect(try gate.check(Data(text.utf8), .init()) == .nothing)
    }

    @Test(arguments: [
        "SELECT pg_catalog.set_config('search_path', '', false);", "SELECT pg_catalog.pg_is_in_recovery()",
        "select proname, oid from pg_catalog.pg_proc where proname in ('lo_open', 'lowrite') and pronamespace = (select oid from pg_catalog.pg_namespace where nspname = 'pg_catalog')",
    ]) func theToolCanAskWhatItNeeds(text: String) throws {
        var gate = try RestoreGate("", tables: [])
        #expect(try gate.check(Data(text.utf8), .init()) == .work)
        #expect(refusal("\(text); DROP TABLE public.payments") != nil)
        #expect(refusal(text.replacing("false", with: "evil()").replacing("recovery()", with: "recovery(evil())").replacing("'lowrite'", with: "'lowrite', evil()")) != nil)
    }

    /// Before the rows of a table, and not in the script, which does not have them.
    @Test func theToolCanChooseASchema() throws {
        #expect(try check("SET search_path = \"My Schema\", pg_catalog") == .work)
        #expect(try check("SET default_tablespace = '';") == .work)
        for text in ["SET session_replication_role = replica;", "SET ROLE admin", "SET search_path = a; DROP TABLE b"] { #expect(refusal(text) != nil, "\(text)") }
    }

    // MARK: Transactions

    @Test func theTransactionIsOne() throws {
        var gate = try RestoreGate("CREATE TABLE a (b int);", tables: ["public users"])
        #expect(throws: DBError.unsupported("The archive has something to run before the transaction of the restore starts. That is not allowed in a restore.")) {
            try gate.check(Data("-- 17\nCREATE TABLE a (b int);".utf8), .init())
        }
        #expect(throws: DBError.self) { try gate.check(Data("COMMIT".utf8), .init()) }
        #expect(try gate.check(Data("BEGIN".utf8), .init()) == .work)
        #expect(throws: DBError.self) { try gate.check(Data("BEGIN".utf8), .init()) }
        #expect(try gate.check(Data("COMMIT".utf8), .init()) == .commit)
        #expect(try gate.check(Data("-- Completed\n".utf8), .init()) == .nothing)
        for late in ["COMMIT", "CREATE TABLE a (b int);", "INSERT INTO public.users VALUES (1);"] {
            #expect(throws: DBError.self) { try gate.check(Data(late.utf8), .init()) }
        }
    }

    @Test(arguments: ["COMMIT;", "COMMIT\n\n", "commit", "END", "ROLLBACK", "BEGIN;", "ABORT", "PREPARE TRANSACTION 'x'", "START TRANSACTION", "SAVEPOINT a"])
    func theArchiveCannotEndIt(statement: String) {
        #expect(refusal(statement, "CREATE TABLE a (b int);\n\(statement);")?.contains("about transactions") == true)
    }

    // MARK: Rows

    @Test(arguments: [
        "COPY public.users (id, \"na\"\"me\") FROM stdin;\n", "copy Public.Users from STDIN;", "COPY public.\"users\" (id) WITH OIDS FROM stdin",
        "INSERT INTO public.users VALUES (1, 'it''s; DROP', NULL, true, DEFAULT, B'01', -1.5e+10, E'a\\'b');", "INSERT INTO public.users DEFAULT VALUES;",
        "INSERT INTO public.users (id, name) OVERRIDING SYSTEM VALUE VALUES\n\t(1, 'a'),\n\t(2, '\\') ON CONFLICT DO NOTHING;",
    ]) func theRowsPass(statement: String) throws {
        #expect(try check(statement) == .work)
    }

    @Test(arguments: [
        "COPY public.users FROM stdin; DROP TABLE public.payments", "COPY public.users FROM '/etc/passwd'", "COPY public.users TO stdout", "COPY public.users FROM stdin WHERE evil(id)",
        "COPY public.users FROM PROGRAM 'id'", "COPY (SELECT 1) TO STDOUT", "INSERT INTO public.users VALUES (evil())", "INSERT INTO public.users VALUES ((SELECT 1))",
        "INSERT INTO public.users SELECT * FROM public.payments", "INSERT INTO public.users SELECT id FROM public.payments UNION VALUES (1)", "INSERT INTO public.users TABLE public.payments",
        "INSERT INTO public.users VALUES (1) ON CONFLICT (id) DO UPDATE SET id = 2", "INSERT INTO public.users VALUES (1) RETURNING evil(1)",
        "INSERT INTO public.users VALUES (1); DROP TABLE public.payments", "INSERT INTO public.users VALUES (1--1)\n, evil())", "INSERT INTO public.users VALUES (1 /* x */, 2)",
        "INSERT INTO public.users VALUES (1", "INSERT INTO public.users VALUES ('a", "INSERT INTO public.users VALUES (current_user)", "INSERT INTO public.users (evil()) VALUES (1)",
        "WITH x AS (DELETE FROM public.payments RETURNING *) INSERT INTO public.users VALUES (1)", "UPDATE public.users SET id = 1", "DELETE FROM public.users", "TRUNCATE public.users",
    ]) func nothingElsePassesForRows(statement: String) {
        #expect(refusal(statement) != nil)
    }

    /// Whatever the reason is, and not only a program.
    @Test func theRefusalSaysItsOwnReason() {
        let start = "The archive has something else among the rows of its tables. "
        #expect(refusal("COPY public.users FROM PROGRAM 'id'") == start + "COPY … PROGRAM runs a program on the server, which is not allowed in a restore.")
        #expect(refusal("COPY public.users FROM nowhere") == start + "This app cannot read what this COPY does, and it could run a program on the server.")
        #expect(refusal("SET client_encoding = 'SJIS'")?.hasPrefix(start + "The file says that its text is in SJIS") == true)
        #expect(refusal("CREATE FUNCTION public.f() RETURNS void LANGUAGE sql BEGIN ATOMIC SELECT 1; DROP TABLE public.payments; END")?.hasPrefix(start) == true)
    }

    @Test func theRowsAreOfTheTablesOfTheList() throws {
        #expect(refusal("COPY public.admins (id) FROM stdin;") == "The archive puts rows in public.admins, which is not in its list of tables. That is not allowed in a restore.")
        #expect(refusal("INSERT INTO other.users VALUES (1);")?.contains("puts rows in other.users") == true)
        // Names can have spaces, dots, quotes, capitals and any letter, and each one is only itself.
        let tables = ["My.Schema we ird.", "public a.b ", "public Ñandú", "public users backup", "public Users"]
        func statement(_ schema: String, _ name: String) -> String { "COPY \"\(schema)\".\"\(name)\" (id) FROM stdin;" }
        for name in [("My.Schema", "we ird."), ("public", "a.b "), ("public", "Ñandú"), ("public", "users backup"), ("public", "Users")] {
            #expect(try check(statement(name.0, name.1), tables: tables) == .work, "\(name)")
        }
        for name in [("My", "Schema we ird."), ("public.a", "b "), ("public", "a.b"), ("public", "a"), ("public", "ñandú"), ("public", "N\u{303}andú"), ("public", "users"), ("public", "backup"),
                     ("public", "users backup "), ("Public", "Users"), ("public", "USERS"), ("public users", "backup")] {
            #expect(refusal(statement(name.0, name.1), tables: tables)?.contains("which is not in its list of tables") == true, "\(name)")
        }
        #expect(refusal("COPY public.Ñandú FROM stdin;", tables: tables) != nil)
        #expect(refusal("COPY public.U&\"\\0055sers\" FROM stdin;", tables: tables) != nil)
        #expect(try check("INSERT INTO public.\"q\"\"uo\"\"\"\"te\" VALUES (1)", tables: ["public q\"uo\"\"te"]) == .work)
        // The server cuts them, and the rest is another name.
        let long = String(repeating: "x", count: 63)
        #expect(try check(statement("public", long), tables: ["public \(long)"]) == .work)
        #expect(refusal(statement("public", long + "y"), tables: ["public \(long)", "public \(long)y"]) != nil)
    }

    /// Archives of before 2018 have no schema in their statements. The tool chooses it before each entry, and so could the archive.
    @Test func aNameWithoutSchemaIsOfTheOneThatTheToolChose() throws {
        #expect(refusal("COPY users FROM stdin;") == "The archive puts rows in users and does not say its schema. That is not allowed in a restore.")
        func check(_ statement: String, _ path: String..., script: String = "") throws -> RestoreGate.Effect {
            var gate = try RestoreGate(script, tables: ["public users", "My\"Schema users"])
            for text in ["BEGIN"] + path { _ = try gate.check(Data(text.utf8), .init()) }
            return try gate.check(Data(statement.utf8), .init())
        }
        // In these words, nothing that runs later in the server can take them to another place.
        #expect(try check("COPY users (id) FROM stdin;\n", "SET search_path = public, pg_catalog") == .rewritten(Data("COPY \"public\".\"users\" (id) FROM stdin;\n".utf8)))
        #expect(try check("INSERT INTO users VALUES (1, 'users');", "SET search_path = public, pg_catalog", "SET search_path = \"My\"\"Schema\", pg_catalog;")
            == .rewritten(Data("INSERT INTO \"My\"\"Schema\".\"users\" VALUES (1, 'users');".utf8)))
        let block = "DO $$ BEGIN PERFORM set_config('search_path', 'hr', false); END $$;"
        #expect(try check("COPY users FROM stdin;", "SET search_path = public, pg_catalog", block, script: block) == .rewritten(Data("COPY \"public\".\"users\" FROM stdin;".utf8)))
        #expect(throws: DBError.unsupported("The archive puts rows in hr.users, which is not in its list of tables. That is not allowed in a restore.")) {
            try check("COPY users FROM stdin;", "SET search_path = public, pg_catalog", "SET search_path = hr, pg_catalog;")
        }
    }

    @Test func aRuleCannotTakeTheRowsToAnotherTable() throws {
        let rule = "CREATE RULE r AS ON INSERT TO public.users DO INSTEAD INSERT INTO public.admins VALUES (new.id);"
        var gate = try RestoreGate(rule, tables: ["public users"])
        for text in ["BEGIN", "INSERT INTO public.users VALUES (1);", rule] { #expect(try gate.check(Data(text.utf8), .init()) == .work) }
        #expect(throws: DBError.unsupported("The archive has CREATE RULE r before the rows of public.users, so it could change them or send them to another table. That is not allowed in a restore.")) {
            try gate.check(Data("INSERT INTO public.users VALUES (1);".utf8), .init())
        }
    }

    /// `pg_dump` writes them after all the rows, of any table.
    @Test(arguments: [
        "CREATE TRIGGER stamp BEFORE INSERT ON public.other FOR EACH ROW EXECUTE FUNCTION public.stamp();", "CREATE CONSTRAINT TRIGGER stamp AFTER INSERT ON public.users FOR EACH ROW EXECUTE FUNCTION public.stamp();",
        "CREATE OR REPLACE TRIGGER stamp BEFORE INSERT ON public.users EXECUTE PROCEDURE public.stamp();", "CREATE EVENT TRIGGER stamp ON ddl_command_start EXECUTE FUNCTION public.stamp();", "CREATE OR REPLACE RULE stamp AS ON INSERT TO public.users DO ALSO DELETE FROM public.b;",
    ]) func nothingRunsForTheRows(code: String) throws {
        for rows in ["COPY public.users FROM stdin;", "INSERT INTO public.users VALUES (1);"] {
            var gate = try RestoreGate("CREATE TABLE public.a (id integer);\n" + code, tables: ["public users"])
            for text in ["BEGIN", rows, "CREATE TABLE public.a (id integer);\n" + code] { #expect(try gate.check(Data(text.utf8), .init()) == .work) }
            #expect(throws: DBError.self) { try gate.check(Data(rows.utf8), .init()) }
        }
    }

    // MARK: What the archive creates

    private func newTables(_ script: String) throws -> Set<String> {
        let file = try TemporaryFile(in: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
        try file.replaceContents(with: Data(script.utf8))
        return Set(try file.read(ArchiveStatements.init).newTables.map(\.text))
    }

    @Test func knowsWhatTablesAreNew() throws {
        #expect(try newTables("""
            CREATE TABLE public.users (id integer);
            CREATE UNLOGGED TABLE public."lo gs" (id integer);
            CREATE FOREIGN TABLE public.far (id integer) SERVER other;
            CREATE TABLE public.part PARTITION OF public.users DEFAULT;
            CREATE TABLE public.if (id integer);
            CREATE TABLE lost (id integer);
            CREATE TABLE IF NOT EXISTS public.maybe (id integer);
            CREATE TEMPORARY TABLE temporary (id integer);
            CREATE VIEW public.v AS SELECT 1;
            CREATE OR REPLACE RECURSIVE VIEW public.r AS SELECT 1;
            CREATE MATERIALIZED VIEW public.m AS SELECT 1;
            CREATE SEQUENCE public.s;
            """) == ["public.users", "public.lo gs", "public.part", "public.if"])
        #expect(try newTables("""
            SET search_path = app, pg_catalog;
            CREATE TABLE a (id integer);
            SET default_tablespace = '';
            SELECT pg_catalog.setval('s', 1, true);
            SELECT pg_catalog.lo_create('5');
            CREATE TABLE if (id integer);
            SET search_path = other, pg_catalog;
            CREATE TABLE a (id integer);
            """) == ["app.a", "app.if", "other.a"])
    }

    /// The table is then somewhere else than where it seems.
    @Test(arguments: [
        "SET search_path = hr;", "SET search_path TO hr, public;", "SET SCHEMA 'hr';", "SET /* x */ search_path = hr, public;", "SET LOCAL search_path = hr, public;", "RESET search_path;",
        "SELECT pg_catalog.set_config('search_path', 'hr', false);", "SELECT pg_catalog.setval('s', set_config('search_path', 'hr', false)::integer);", "DO $$ anything $$;",
        "SET \"search_path\" = hr, public;", "SET default_tablespace = '';",
    ]) func aTableOfAnUnknownSchemaIsNotNew(statement: String) throws {
        let isHarmless = statement.contains("tablespace")
        #expect(try newTables("SET search_path = public, pg_catalog;\n\(statement)\nCREATE TABLE users (id integer);") == (isHarmless ? ["public.users"] : []))
    }

    /// After one of these, a name of the archive can be of a table that was there before.
    @Test(arguments: [
        "ALTER TABLE public.users RENAME TO old;", "ALTER TABLE hr.users SET SCHEMA public;", "alter schema hr rename to app;", "ALTER TABLE IF EXISTS ONLY public.\"us ers\" /* x */ RENAME -- y\n TO old;",
        "ALTER INDEX public.users RENAME TO old;", "ALTER EXTENSION x SET SCHEMA public;",
    ]) func namesCannotMove(statement: String) {
        #expect(throws: DBError.self) { try newTables(statement) }
    }

    @Test(arguments: [
        "ALTER TABLE ONLY public.users ALTER COLUMN rename SET DEFAULT 'RENAME TO';", "ALTER TABLE public.rename OWNER TO ana;", "ALTER FUNCTION public.f() SET search_path TO 'a';",
        "ALTER PUBLICATION p ADD TABLES IN SCHEMA public;", "ALTER TABLE t ALTER c SET DEFAULT 'x';",
    ]) func theRestOfTheChangesArePossible(statement: String) throws {
        #expect(try newTables(statement) == [])
    }

    @Test func aLongChangeCanHideNothing() throws {
        let long = String(repeating: "x, ", count: 40_000)
        for statement in ["ALTER TABLE /* \(long) */ public.users RENAME TO old;", "ALTER TABLE \"\(long)\" RENAME TO old;", "ALTER TABLE \(String(repeating: " ", count: 70_000)) public.users SET SCHEMA hr;"] {
            #expect(throws: DBError.self) { try newTables(statement) }
        }
        for statement in ["ALTER TABLE t ALTER c SET DEFAULT '\(long)';", "ALTER TABLE ONLY public.users ADD CONSTRAINT c CHECK (id IN (\(long.replacing("x", with: "1"))1));"] {
            #expect(try newTables(statement) == [])
        }
    }

    private func extendedTables(_ script: String) throws -> [String] {
        let file = try TemporaryFile(in: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
        try file.replaceContents(with: Data(script.utf8))
        return try file.read(ArchiveStatements.init).extendedTables.map(\.text)
    }

    /// The rows of a part of a table are also rows of the table, whatever the name of the part is.
    @Test func knowsWhatTablesGetTheRowsOfOthers() throws {
        #expect(try extendedTables("""
            CREATE TABLE public.whole (id integer) PARTITION BY RANGE (id);
            CREATE TABLE public.a PARTITION OF public.whole DEFAULT;
            CREATE TABLE public.b PARTITION OF public."us ers" FOR VALUES FROM (1) TO (2);
            CREATE TABLE public.c (id integer, CONSTRAINT x CHECK (id > 0) NO INHERIT) INHERITS (public.whole, app.admins, public."us ers") WITH (fillfactor='70');
            CREATE FOREIGN TABLE public.d (id integer) INHERITS (public.e) SERVER other;
            CREATE TABLE public.inherits (partition integer);
            ALTER TABLE ONLY public.whole ATTACH PARTITION public.inherits FOR VALUES IN (1);
            ALTER TABLE ONLY public.logs ATTACH PARTITION public.a FOR VALUES IN (1);
            ALTER TABLE IF EXISTS public.a INHERIT public.f;
            ALTER TABLE ONLY public.a ALTER COLUMN inherit SET DEFAULT 1;
            ALTER TABLE public.a NO INHERIT public.g;
            ALTER INDEX public.i ATTACH PARTITION public.j;
            """) == ["public.us ers", "app.admins", "public.e", "public.logs", "public.f"])
        #expect(try extendedTables("SET search_path = app, pg_catalog;\nCREATE TABLE a () INHERITS (b, c);\nCREATE TABLE b (id integer);") == ["app.c"])
        #expect(try extendedTables("""
            CREATE TABLE public.a (id integer);
            ALTER TABLE ONLY public.a ALTER COLUMN email SET NOT NULL, INHERIT public.b;
            ALTER TABLE public.a * INHERIT public.c;
            ALTER TABLE public.d * ATTACH PARTITION public.a DEFAULT;
            ALTER TABLE public.a ADD CONSTRAINT c CHECK (id IN (1, 2)) NO INHERIT, ALTER COLUMN inherit SET NOT NULL, ALTER COLUMN attach SET DEFAULT f(1, 2), INHERIT public.e;
            ALTER TABLE public.a ALTER COLUMN b SET DEFAULT '\(String(repeating: "x", count: 100_000))', INHERIT public.f;
            """) == ["public.b", "public.c", "public.d", "public.e", "public.f"])
        #expect(throws: DBError.self) { try extendedTables("CREATE TABLE public.a (); ALTER TABLE public.a INHERIT public.U&\"\\0055sers\";") }
        #expect(throws: DBError.self) { try extendedTables("CREATE TABLE public.a (); ALTER TABLE public.b ATTACH public.a;") }
        #expect(throws: DBError.self) { try extendedTables("CREATE TABLE public.a () INHERITS (public.U&\"\\0055sers\");") }
        #expect(throws: DBError.self) { try extendedTables("CREATE TABLE public.a (id integer DEFAULT length('\(String(repeating: "x", count: 5 << 20))')) INHERITS (public.b);") }
    }

    /// `DROP TABLE public.a` would then take the other one with it.
    @Test(arguments: ["ALTER TABLE public.a ATTACH PARTITION public.users DEFAULT;", "ALTER TABLE public.a * ATTACH PARTITION public.users DEFAULT;", "ALTER TABLE public.users INHERIT public.a;", "ALTER TABLE public.users SET LOGGED, INHERIT public.a;"])
    func aTableOfTheDatabaseIsNotAPartOfANewOne(statement: String) throws {
        #expect(throws: DBError.unsupported("The archive makes public.users a part of public.a, and does not create it. pg_dump never does that, and the archive cannot be restored.")) {
            try extendedTables("CREATE TABLE public.a (id integer);\n\(statement)")
        }
        #expect(try extendedTables("CREATE TABLE public.a (id integer);\nCREATE FOREIGN TABLE public.users (id integer) SERVER s;\n\(statement)") == [])
    }

    /// `pg_dump` writes nothing like these, and what the app does not see cannot be shown.
    @Test(arguments: ["CREATE /* x */ VIEW public.v AS SELECT 1;", "CREATE VIEW v AS SELECT 1;", "CREATE TABLE public.Ñandú (id integer);", "CREATE TABLE public.U&\"\\0055sers\" (id integer);"])
    func aRelationThatNobodyCanReadIsRefused(statement: String) {
        #expect(throws: DBError.self) { try newTables(statement) }
    }

    // MARK: How the server reads it

    /// With the old strings, `\'` is a quote inside a string. What the lexer takes for a string is a statement for the server.
    @Test func aStatementCannotHideBehindOldStrings() throws {
        let old = RestoreGate.Reading(hasStandardStrings: false)
        #expect(refusal("SELECT '\\'\\'; COPY t FROM PROGRAM ''id'' --'", "SELECT '\\'\\'; COPY t FROM PROGRAM ''id'' --'", reading: old) != nil)
        #expect(refusal("SELECT 'a\\''; COPY t FROM PROGRAM 'id'") != nil)
        #expect(refusal("INSERT INTO public.users VALUES ('\\'); DROP TABLE a; --');", reading: old) == nil)
        #expect(refusal("INSERT INTO public.users VALUES ('\\'); DROP TABLE a; --');") != nil)
        // The archive says itself that its strings are old, and every statement after that is read in that way.
        let script = "SET standard_conforming_strings = off;\nCOMMENT ON TABLE a IS 'it\\'s';", comment = "COMMENT ON TABLE a IS 'it\\'s';\n\n"
        #expect(try check(comment, script, reading: old) == .work)
        #expect(refusal(comment, script) != nil)
        // Something changed them behind its back.
        #expect(refusal("COMMENT ON TABLE a IS 'x';", "COMMENT ON TABLE a IS 'x';", reading: old)
            == "The archive changes standard_conforming_strings in a way that \(AppIdentity.appName) cannot follow. That is not allowed in a restore.")
    }

    @Test(arguments: ["SJIS", "GBK", "BIG5", "GB18030", "UHC", "JOHAB", "SHIFT_JIS_2004"]) func aStatementCannotHideBehindAnEncoding(encoding: String) throws {
        // In these, the last byte of a character can be a backslash. `Ã\'` is then the end of the string.
        let hidden = "COMMENT ON TABLE public.users IS E'Ã\\'; COPY public.users FROM PROGRAM $$x$$; --';"
        #expect(try check(hidden, hidden, reading: .init(encoding: "UTF8")) == .work)
        #expect(refusal(hidden, hidden, reading: .init(encoding: encoding))?.contains("in \(encoding), an encoding in which") == true)
        #expect(throws: DBError.self) { try RestoreGate("SET client_encoding = '\(encoding.lowercased())';", tables: []) }
        #expect(throws: DBError.self) { try RestoreGate("SET NAMES '\(encoding)';", tables: []) }
    }

    @Test(arguments: ["LATIN1", "EUC_JP", "WIN1252", "SQL_ASCII", "UTF8"]) func theOtherEncodingsAreFine(encoding: String) throws {
        #expect(try check("CREATE TABLE a (b int);", "SET client_encoding = '\(encoding)';\nCREATE TABLE a (b int);", reading: .init(encoding: encoding)) == .work)
    }
}
