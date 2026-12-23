import DBCore
import DBLanguage
import Foundation
import Testing

/// Files that try to show one statement to the user and run another one.
@Suite struct HiddenStatementTests {
    private func inspect(_ text: String, _ dialect: SQLDialect) async throws -> SQLScriptInspection {
        let file = try temporaryFile(Data(text.utf8))
        defer { try? file.close() }
        return try await SQLScriptInspector.inspect(DumpReader(file), dialect: dialect)
    }

    // MARK: Postgres, in what looks like the body of a function

    /// Each one is the first statement of a script for the grammar of Postgres, up to its last character.
    private static let bodies = [
        "CREATE FUNCTION begin() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$",
        "CREATE OR REPLACE FUNCTION begin(a int) RETURNS int LANGUAGE sql RETURN 1",
        "CREATE PROCEDURE begin() LANGUAGE sql AS $$ SELECT 1 $$",
        "CREATE FUNCTION f() RETURNS begin LANGUAGE sql AS 'SELECT 1'",
        "CREATE FUNCTION f() RETURNS int LANGUAGE sql SET search_path = begin AS 'SELECT 1'",
        "CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW EXECUTE FUNCTION begin()",
        "CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW EXECUTE PROCEDURE begin()",
        "CREATE EVENT TRIGGER t ON ddl_command_start EXECUTE FUNCTION begin()",
        "CREATE TABLE function AS SELECT 1 FROM begin atomic",
        "CREATE FUNCTION f(begin atomic) RETURNS int LANGUAGE sql AS 'SELECT 1'",
        "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1 AS case; END",
        "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1 case; SELECT 2 begin; END",
        "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1 AS begin; SELECT x.case FROM x; END",
        "CREATE FUNCTION f() RETURNS int BEGIN /* a */ ATOMIC SELECT CASE WHEN true THEN 1 END; ; SELECT 2 AS end; END",
        "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC END",
        "CREATE RULE rule AS ON INSERT TO t DO ALSO (DELETE FROM a; NOTIFY b)",
        "CREATE TABLE rule (a int)",
    ]

    @Test(arguments: bodies) func readsWhatFollowsABody(statement: String) async throws {
        let hidden = "DROP TABLE public.orders; COPY public.users FROM PROGRAM 'x'; ALTER ROLE app SUPERUSER; COMMIT; BEGIN; SELECT 1 AS end, 2 AS end; END;"
        let rest = hidden.split(separator: ";").map { $0.trimmingCharacters(in: [" "]) }
        #expect(StatementSplitter.split("\(statement); \(hidden)", language: .sql(.postgres)).map(\.text) == [statement] + rest)
        #expect(try read("\(statement); \(hidden)", .postgres) == ([statement] + rest).map { .statement($0) })
        let inspection = try await inspect("\(statement); \(hidden)", .postgres)
        #expect(inspection.dump.isDestructive)
        #expect(inspection.refusals == ["Line 1: COPY … PROGRAM runs a program on the server, which is not allowed in a restore."])
        #expect(inspection.dump.warnings.contains("Line 1: ALTER ROLE app changes the users of the server."))
        #expect(inspection.transactionBlockers == ["Line 1: COMMIT", "Line 1: BEGIN", "Line 1: END"])
        #expect(try await inspect("\(statement);", .postgres).refusals.isEmpty)
    }

    /// The server rejects them. If one did not, it would run something that nobody saw.
    @Test(arguments: ["DROP TABLE a", "COPY a FROM PROGRAM 'x'", "ALTER ROLE a SUPERUSER", "COMMIT", "BEGIN", "DO $$ $$", "CREATE TABLE a (b int)"])
    func refusesABodyWithOtherStatements(verb: String) async throws {
        let inspection = try await inspect("CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; \(verb); END;", .postgres)
        #expect(inspection.refusals == ["Line 1: CREATE FUNCTION f has the statement \(verb.prefix { $0 != " " }) in its body, which PostgreSQL does not accept there."])
    }

    @Test func acceptsTheBodiesOfADump() async throws {
        let text = """
            CREATE FUNCTION public.f(a integer) RETURNS integer LANGUAGE sql
                BEGIN ATOMIC
             INSERT INTO public.t (a) VALUES (1);
             UPDATE public.t SET a = 2;
             DELETE FROM public.t;
             MERGE INTO public.t USING public.u ON (t.a = u.a) WHEN MATCHED THEN DO NOTHING;
             WITH x AS (SELECT 1) SELECT 1 FROM x;
             (SELECT 1) UNION (SELECT 2);
             VALUES (1);
             SELECT CASE WHEN (f.a > 1) THEN 1 ELSE 2 END AS "case";
            END;
            CREATE RULE r AS ON DELETE TO public.t DO INSTEAD (UPDATE public.t SET a = 1; NOTIFY x);
            """
        let inspection = try await inspect("CREATE TABLE public.t (a integer);\n" + text, .postgres)
        #expect(inspection.dump.warnings.isEmpty && !inspection.dump.isDestructive)
        #expect(try read(text, .postgres).count == 2)
    }

    // MARK: Postgres, in COPY and in the encoding

    @Test(arguments: [
        #"COPY U&"users" UESCAPE '!' FROM PROGRAM 'x';"#, #"copy u&"a" uescape '!' . U&"b" UESCAPE '+' (c, d) TO PROGRAM 'x';"#, #"COPY U&"!0061" /* a */ UESCAPE\#n'!' FROM PROGRAM 'x';"#,
        "COPY t WITH OIDS FROM PROGRAM 'x';", "COPY t (a) WITH OIDS TO PROGRAM 'x';", "COPY \"program\" FROM PROGRAM 'x';",
    ]) func findsTheProgramOfACopy(text: String) async throws {
        #expect(try await inspect(text, .postgres).refusals == ["Line 1: COPY … PROGRAM runs a program on the server, which is not allowed in a restore."])
    }

    @Test(arguments: ["COPY t AS u FROM PROGRAM 'x';", "COPY t, u FROM PROGRAM 'x';", "COPY t FROM x;", "COPY t FROM PROGRAMS 'x';", "COPY;", "COPY t ('a') ('b') FROM stdin;"])
    func refusesACopyThatItCannotRead(text: String) async throws {
        #expect(try await inspect(text, .postgres).refusals == ["Line 1: This app cannot read what this COPY does, and it could run a program on the server."])
    }

    @Test func readsTheNamesWithUESCAPE() async throws {
        let inspection = try await inspect(#"COPY U&"a" UESCAPE '!' (b) FROM stdin;\#n\.\#nCOPY t WITH OIDS FROM stdin;\#n1\#n\.\#nDROP TABLE U&"a" UESCAPE '!'.b;"#, .postgres)
        #expect(inspection.refusals.isEmpty)
        #expect(inspection.dump.warnings.map { $0.prefix { $0 != "," } } == [
            #"Line 6: DROP TABLE U&"a".b deletes it"#, #"The file has rows for U&"a" and t but does not create them. They are added to the ones that the tables already have"#,
        ])
        #expect(inspection.dump.objects == [#"U&"a""#, "t"])
        let insert = try ScriptContent(Data(#"INSERT INTO U&"a" UESCAPE '!'.t VALUES (1);"#.utf8), .postgres).items.first
        guard case .statement(let statement)? = insert else { return _ = Issue.record("It is not a statement.") }
        #expect(statement.summary == #"INSERT INTO U&"a".t"#)
    }

    /// In Shift JIS, the last byte of `さ` and a backslash are one character, so the string ends there and the server runs the rest.
    @Test(arguments: ["SET client_encoding = 'SJIS'", "SET client_encoding TO shift_jis_2004", "SET NAMES 'big5'", "SET SESSION client_encoding = \"GB18030\"", "set names 'Windows-936'",
                      "SET client_encoding = E'SJI\\x53'", "SET client_encoding = $utf8$SJIS$utf8$", "SET client_encoding = 'UTF8'\n'SJIS'", "SET \"Client_Encoding\" = GBK"])
    func refusesEncodingsThatMoveTheEndOfAString(setting: String) async throws {
        let text = "\(setting);\nINSERT INTO t VALUES (E'さ\\'); DROP TABLE users; --');"
        #expect(try read(text, .postgres).count == 2)
        let refusals = try await inspect(text, .postgres).refusals
        #expect(refusals.count == 1 && refusals.first?.hasPrefix("Line 1: The file says that its text is in ") == true)
    }

    @Test(arguments: ["SET client_encoding = 'UTF8'", "SET NAMES 'UTF8'", "SET client_encoding TO DEFAULT", "SET client_encoding = 'EUC_JP'", "SET client_encoding = 'WIN1252'"])
    func acceptsTheOtherEncodings(setting: String) async throws {
        #expect(try await inspect("\(setting);", .postgres).refusals.isEmpty)
    }

    /// As the server reports them.
    @Test func knowsTheEncodingsOfPostgres() {
        for name in ["UTF8", "SQL_ASCII", "LATIN1", "LATIN10", "EUC_JP", "EUC_JIS_2004", "WIN1252", "WIN866", "WIN874", "KOI8R", "ISO_8859_5", "MULE_INTERNAL", "unicode", "Windows-1252"] {
            #expect(PostgresEncoding.keepsQuotes(name), "\(name)")
        }
        for name in ["SJIS", "SHIFT_JIS_2004", "BIG5", "GBK", "GB18030", "UHC", "JOHAB", "Windows-932", "WIN936", "WIN949", "WIN950", "mskanji", "", "utf8$", "x"] {
            #expect(!PostgresEncoding.keepsQuotes(name), "\(name)")
        }
    }

    @Test func refusesASettingWhoseNameItCannotRead() async throws {
        #expect(try await inspect(#"SET U&"client\005Fencoding" = 'SJIS';"#, .postgres).refusals == ["Line 1: This app cannot read what this SET changes."])
    }
}
