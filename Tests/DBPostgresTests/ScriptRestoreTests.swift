@testable import DBPostgres
import DBCore
import DBLanguage
import Foundation
import System
import Testing

/// SQL files, which this app runs by itself (DMP-10).
@Suite struct ScriptRestoreTests {
    private struct Outcome {
        var report: DumpReport?
        var error: DBError?
        var server: FakePostgres
        /// Without what the session does when it opens, and what a restore always does around.
        var statements: [String]
        var copied: [Data] { server.record.current.copied }
        var message: String { error?.localizedDescription ?? "" }
    }

    private static let start = ["SELECT pg_catalog.pg_backend_pid()", "SET standard_conforming_strings = on", "SET client_min_messages = warning", "SET statement_timeout = 0"]

    private static func accept(_ text: String) -> Reply {
        if text.hasPrefix("COPY"), text.uppercased().hasSuffix("STDIN") { return .copyRows() }
        if text.hasPrefix("SELECT") { return .rows([FakeColumn("x", 25)], [["1"]]) }
        if text.hasPrefix("INSERT") { return .command("INSERT 0 2") }
        return .command(text.split(separator: " ").prefix(2).joined(separator: " "))
    }

    private func restore(_ text: String, _ options: RestoreOptions = .init(), settings: FakePostgres.Settings = .init(), progress: ProgressLog = ProgressLog(),
                         purpose: SessionPurpose = .interactive(readOnly: false), answer: @escaping @Sendable (String) -> Reply = accept) async throws -> Outcome {
        try await restore(Data(text.utf8), options, settings: settings, progress: progress, purpose: purpose, answer: answer)
    }

    private func restore(_ data: Data, _ options: RestoreOptions = .init(), settings: FakePostgres.Settings = .init(), progress: ProgressLog = ProgressLog(),
                         purpose: SessionPurpose = .interactive(readOnly: false), answer: @escaping @Sendable (String) -> Reply = accept) async throws -> Outcome {
        let server = try await FakePostgres(settings, answer: answer), folder = try TemporaryFolder(), file = try folder.file("dump.sql", data)
        defer { try? file.close() }
        let session = try await server.connect(purpose), marker = server.statements.count, input = try DumpReader(file)
        var report: DumpReport?
        let error = await dbError { report = try await session.restore(DumpInspection(format: .sql, engine: .postgres), from: input, options: options, progress: progress.handler) }
        #expect(await session.isAlive == server.record.current.connectionsAreFine)
        return Outcome(report: report, error: error, server: server, statements: server.statements(after: marker))
    }

    // MARK: Working

    private static let dump = """
        --
        -- PostgreSQL database dump
        --
        \\restrict abc123
        -- Dumped from database version 16.2
        SET transaction_timeout = 0;
        SET client_encoding = 'UTF8';
        SELECT pg_catalog.set_config('search_path', '', false);
        CREATE TABLE public.users (
            id integer,
            name text
        );
        ALTER TABLE public.users OWNER TO ana;
        COPY public.users (id, name) FROM stdin;
        1\tana; it's
        2\t\\N
        \\.
        CREATE TABLE public.notes (id integer);
        INSERT INTO public.notes VALUES (1), (2);
        ALTER TABLE ONLY public.users
            ADD CONSTRAINT users_pkey PRIMARY KEY (id);
        GRANT SELECT ON TABLE public.users TO reader;
        --
        -- PostgreSQL database dump complete
        --
        \\unrestrict abc123

        """

    @Test func restoresWhatPgDumpWrites() async throws {
        let progress = ProgressLog()
        let outcome = try await restore(Self.dump, progress: progress)
        #expect(outcome.error == nil)
        #expect(outcome.statements == Self.start + ["BEGIN", "SET client_encoding = 'UTF8'", "SELECT pg_catalog.set_config('search_path', '', false)",
            "CREATE TABLE public.users (\n    id integer,\n    name text\n)", "COPY public.users (id, name) FROM stdin", "CREATE TABLE public.notes (id integer)",
            "INSERT INTO public.notes VALUES (1), (2)", "ALTER TABLE ONLY public.users\n    ADD CONSTRAINT users_pkey PRIMARY KEY (id)", "COMMIT", "DISCARD ALL"])
        #expect(outcome.copied == [Data("1\tana; it's\n2\t\\N\n".utf8)])
        #expect(outcome.report == DumpReport(objects: 2, items: 4, bytes: Int64(Self.dump.utf8.count), warnings: ["Owners and privileges were not restored."]))
        #expect(progress.all.first == DumpProgress(current: "Checking the file", totalBytes: Int64(Self.dump.utf8.count)))
        #expect(progress.all.last == DumpProgress(completedObjects: 2, totalObjects: 2, bytes: Int64(Self.dump.utf8.count), totalBytes: Int64(Self.dump.utf8.count)))
    }

    @Test func keepsOwnersAndPrivilegesWhenAsked() async throws {
        let outcome = try await restore(Self.dump, .init(skipsOwnership: false))
        #expect(outcome.statements.contains("ALTER TABLE public.users OWNER TO ana"))
        #expect(outcome.statements.contains("GRANT SELECT ON TABLE public.users TO reader"))
        #expect(outcome.report?.warnings == [])
    }

    @Test(arguments: [
        "ALTER FUNCTION public.f(a integer, b text) OWNER TO \"Ana María\"", "alter schema x owner to ana", "ALTER LARGE OBJECT 16400 OWNER TO ana /* x */",
        "REVOKE ALL ON SCHEMA public FROM PUBLIC", "ALTER DEFAULT PRIVILEGES FOR ROLE ana GRANT SELECT ON TABLES TO b", "SET SESSION AUTHORIZATION 'ana'",
        "RESET SESSION AUTHORIZATION", "SET ROLE ana", "SET LOCAL ROLE ana", "SET role = ana", "GRANT a TO b", "REASSIGN OWNED BY a TO b",
    ]) func leavesOutOwnersAndPrivileges(statement: String) async throws {
        let outcome = try await restore("CREATE TABLE a (b int);\n\(statement);\nCREATE TABLE c (d int);")
        #expect(outcome.statements == Self.start + ["BEGIN", "CREATE TABLE a (b int)", "CREATE TABLE c (d int)", "COMMIT", "DISCARD ALL"])
        #expect(outcome.report?.warnings == ["Owners and privileges were not restored."])
    }

    @Test(arguments: [
        "ALTER TABLE a ADD COLUMN owner int", "ALTER TABLE a ADD b int, OWNER TO ana", "ALTER TABLE a RENAME COLUMN \"OWNER\" TO b", "SET search_path = ana",
        "COMMENT ON TABLE a IS 'OWNER TO ana'", "INSERT INTO a VALUES ('GRANT x')", "SET default_tablespace = ''",
    ]) func leavesOutNothingElse(statement: String) async throws {
        let outcome = try await restore("\(statement);")
        #expect(outcome.statements.contains(statement))
        #expect(outcome.report?.warnings == [])
    }

    /// In the encoding that the file chose, whatever it is.
    @Test func sendsTheBytesOfTheRowsAsTheyAre() async throws {
        let rows = Data([0x31, 0x09, 0xF1, 0xFF, 0x0A])
        let outcome = try await restore(Data("SET client_encoding = 'LATIN1';\nCOPY t FROM stdin;\n".utf8) + rows + Data("\\.\n".utf8))
        #expect(outcome.error == nil)
        #expect(outcome.copied == [rows])
    }

    @Test func aFileOfManyMegabytesGoesInPieces() async throws {
        let row = Data((String(repeating: "x", count: 999) + "\n").utf8), count = 24_000
        var data = Data("COPY t FROM stdin;\n".utf8)
        for _ in 0..<count { data += row }
        let progress = ProgressLog()
        let outcome = try await restore(data + Data("\\.\nCREATE TABLE u (a int);\n".utf8), progress: progress)
        #expect(outcome.report?.items == count)
        #expect(outcome.copied.first?.count == count * row.count)
        let largest = outcome.server.record.current.largestPiece
        #expect(largest > 0 && largest <= 1 << 18)
        #expect(progress.all.map(\.bytes) == progress.all.map(\.bytes).sorted())
    }

    // MARK: One transaction

    /// `pg_dump` writes them around large objects.
    @Test func leavesOutTheTransactionsOfTheFile() async throws {
        let outcome = try await restore("""
            BEGIN;
            SELECT pg_catalog.lo_open('16400', 131072);
            COMMIT;
            START TRANSACTION;
            CREATE TABLE a (b int);
            END TRANSACTION;
            BEGIN;
            COMMIT AND NO CHAIN;
            """)
        #expect(outcome.statements == Self.start + ["BEGIN", "SELECT pg_catalog.lo_open('16400', 131072)", "CREATE TABLE a (b int)", "COMMIT", "DISCARD ALL"])
        #expect(outcome.error == nil)
    }

    @Test(arguments: ["COMMIT PREPARED 'x'", "COMMIT AND CHAIN"]) func stopsAtATransactionThatIsNotSimple(statement: String) async throws {
        let outcome = try await restore("CREATE TABLE a (b int);\n\(statement);")
        #expect(outcome.error == .unsupported("Line 2: this COMMIT does not work inside the transaction of the restore. Nothing was restored."))
        #expect(outcome.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test func runsOneByOneWhatDoesNotFitInATransaction() async throws {
        let text = "CREATE TABLE a (b int);\nBEGIN;\nINSERT INTO a VALUES (1);\nCOMMIT;\nCREATE INDEX CONCURRENTLY i ON a (b);\nCREATE TABLE c (d int);"
        let good = try await restore(text)
        #expect(good.statements == Self.start + ["CREATE TABLE a (b int)", "BEGIN", "INSERT INTO a VALUES (1)", "COMMIT", "CREATE INDEX CONCURRENTLY i ON a (b)",
                                                 "CREATE TABLE c (d int)", "DISCARD ALL"])
        let bad = try await restore(text) { $0.hasPrefix("CREATE INDEX") ? .error(code: "42703", message: "column \"b\" does not exist", extra: ["P": "35"]) : Self.accept($0) }
        #expect(bad.error?.serverError?.message == """
            Line 5, column 35, CREATE INDEX i: column "b" does not exist. The first 4 statements stay in the database, because the file has some that do \
            not work inside a transaction.
            """)
        // What came after the last BEGIN is undone.
        let inside = try await restore(text) { $0.hasPrefix("INSERT") ? .error(code: "23505", message: "duplicate key") : Self.accept($0) }
        #expect(inside.message.contains("The first statement stays"))
        #expect(inside.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test func tellsAboutATransactionWithoutEnd() async throws {
        let outcome = try await restore("VACUUM;\nBEGIN;\nINSERT INTO a VALUES (1);\n")
        #expect(outcome.report?.warnings == ["The file does not end its last transaction, so the server undid the last 2 statements."])
        #expect(outcome.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test func theServerCanRefuseTheEnd() async throws {
        let late = try await restore("CREATE TABLE a (b int);", settings: .init(commit: .error(code: "23503", message: "violates foreign key")))
        #expect(late.error?.serverError?.message == "violates foreign key. Nothing was restored.")
        let undone = try await restore("CREATE TABLE a (b int);", settings: .init(commit: .command("ROLLBACK")))
        #expect(undone.error == .conflict("The server rolled back the transaction at its end. Nothing was restored."))
        let lost = try await restore("CREATE TABLE a (b int);", settings: .init(commit: .hangUp))
        #expect(lost.error == .outcomeUnknown("The connection dropped before the server confirmed the restore. Either everything was restored, or nothing."))
    }

    // MARK: Refusing

    @Test(arguments: ["\\! touch /tmp/x", "\\i other.sql", "\\copy t FROM 'x'", "\\connect other", "COPY t FROM PROGRAM 'id';"])
    func refusesBeforeTheServerGetsAnything(line: String) async throws {
        let outcome = try await restore("CREATE TABLE a (b int);\n\(line)\n")
        #expect(outcome.error?.isUnsupported == true)
        #expect(outcome.message.hasPrefix("Line 2: "))
        #expect(outcome.message.hasSuffix("Nothing was restored."))
        #expect(outcome.statements.isEmpty)
    }

    @Test(arguments: ["CREATE TABLE a (b int);\nINSERT INTO a VALUES ('x", "CREATE TABLE a (b int);\nCOPY a FROM stdin;\n1\n", "SELECT 1;\0"])
    func aBrokenFileChangesNothing(text: String) async throws {
        let outcome = try await restore(text)
        guard case .file? = outcome.error else { throw TestFailure("\(String(describing: outcome.error))") }
        #expect(outcome.statements.isEmpty)
    }

    @Test func tellsThatAFileCannotReplace() async throws {
        let plain = try await restore(Self.dump, .init(replacesExisting: true))
        #expect(plain.message.contains("cannot replace what exists"))
        #expect(plain.statements.isEmpty)
        let clean = try await restore("DROP TABLE IF EXISTS a;\nCREATE TABLE a (b int);", .init(replacesExisting: true))
        #expect(clean.report?.warnings == ["Only what the file itself drops was replaced."])
    }

    @Test func needsASessionThatCanWrite() async throws {
        let outcome = try await restore("CREATE TABLE a (b int);", purpose: .agent(readOnly: true))
        #expect(outcome.error == .unsupported("This session is read-only."))
        #expect(outcome.statements.isEmpty)
    }

    @Test func refusesTheDumpOfAnotherEngine() async throws {
        let server = try await FakePostgres(), folder = try TemporaryFolder(), session = try await server.connect()
        for inspection in [DumpInspection(format: .sql, engine: .mysql), DumpInspection(format: .redisKeys)] {
            let input = try DumpReader(folder.file())
            #expect(await dbError { try await session.restore(inspection, from: input, options: .init()) { _ in } } == .unsupported("This is not a dump of PostgreSQL."))
        }
    }

    /// The session itself still refuses to copy: only a restore has where to take the rows from.
    @Test func executeStillRefusesToCopy() async throws {
        let server = try await FakePostgres(answer: Self.accept), session = try await server.connect()
        #expect(await dbError { try await session.execute("COPY t FROM STDIN", options: .init()) } == .unsupported(PostgresSession.copyMessage))
    }

    // MARK: Errors

    @Test func tellsWhereTheErrorIs() async throws {
        let outcome = try await restore("-- one\n\nCREATE TABLE a (b int);\nCREATE TABLE ñ (\n  c text,\n  d mising\n);") {
            // The position is in characters.
            $0.contains("mising") ? .error(code: "42704", message: "type \"mising\" does not exist", extra: ["P": "32", "H": "Check it."]) : Self.accept($0)
        }
        let error = try #require(outcome.error?.serverError)
        #expect(error.message == "Line 6, column 5, CREATE TABLE ñ: type \"mising\" does not exist. Nothing was restored.")
        #expect(error.code == "42704")
        #expect(error.hint == "Check it.")
        #expect(outcome.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test func tellsWhichRowTheServerRefused() async throws {
        let context = "COPY t, line 2, column a: \"x\""
        let outcome = try await restore("CREATE TABLE t (a int);\nCOPY t (a)\n  FROM stdin;\n1\nx\n3\n\\.\nCREATE TABLE u (a int);") {
            $0.hasPrefix("COPY") ? .copyRows(failsAfter: 0, message: "invalid input syntax for type integer: \"x\"", context: context) : Self.accept($0)
        }
        #expect(outcome.error?.serverError?.message == "Line 5, COPY t: invalid input syntax for type integer: \"x\". Nothing was restored.")
        #expect(outcome.error?.serverError?.detail == context)
        #expect(!outcome.statements.contains { $0.contains("TABLE u") })
    }

    /// The server stops listening halfway, with most of the rows still in the file.
    @Test(.timeLimit(.minutes(1))) func anErrorInTheMiddleOfManyRows() async throws {
        let text = "COPY t FROM stdin;\n\(String(repeating: "\(String(repeating: "y", count: 99))\n", count: 200_000))\\.\n"
        let outcome = try await restore(text) { $0.hasPrefix("COPY") ? .copyRows(failsAfter: 1 << 20, message: "no more") : Self.accept($0) }
        #expect(outcome.error?.serverError?.message == "Line 1, COPY t: no more. Nothing was restored.")
        #expect(outcome.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test func tellsWhenTheConnectionDrops() async throws {
        let whole = try await restore("CREATE TABLE a (b int);\nCREATE TABLE c (d int);") { $0.hasSuffix("c (d int)") ? .hangUp : Self.accept($0) }
        #expect(whole.error?.isConnection == true)
        #expect(whole.message.contains("It was at line 2, CREATE TABLE c. Nothing was restored."))
        let parts = try await restore("VACUUM;\nCREATE TABLE c (d int);") { $0.hasPrefix("CREATE") ? .hangUp : Self.accept($0) }
        #expect(parts.error?.isOutcomeUnknown == true)
        #expect(parts.message.contains("The first statement stays"))
    }

    @Test func doesNotLetReadingTakeThePlaceOfRestoring() async throws {
        let outcome = try await restore("COPY t TO STDOUT;") { $0.hasPrefix("COPY") ? .copyOut(rows: 100_000, tag: "COPY 100000") : Self.accept($0) }
        #expect(outcome.error == .unsupported("Line 1: COPY t reads data instead of restoring it. Nothing was restored."))
    }

    @Test func aServerThatSkipsTheRowsIsAnError() async throws {
        let outcome = try await restore("COPY t FROM stdin;\n1\n\\.\n") { $0.hasPrefix("COPY") ? .command("COPY 1") : Self.accept($0) }
        #expect(outcome.error?.isProtocolViolation == true)
    }

    /// If the file and the server disagree on what a string is, a string could run.
    @Test func stopsWhenItCannotFollowTheStrings() async throws {
        let change = Bytes.message("S", Bytes().string("standard_conforming_strings").string("off")) + Bytes.message("C", Bytes().string("DO"))
        let hidden = try await restore("DO $$ something $$;\nCREATE TABLE a (b int);") { $0.hasPrefix("DO") ? .raw(change) : Self.accept($0) }
        #expect(hidden.message.hasPrefix("Line 1: DO changes standard_conforming_strings"))
        #expect(!hidden.statements.contains { $0.contains("TABLE a") })
        let open = try await restore("SET standard_conforming_strings = off;\nINSERT INTO a VALUES ('it\\'s');\nSET standard_conforming_strings = 'on';\nINSERT INTO a VALUES ('\\');")
        #expect(open.error == nil)
        #expect(open.statements.contains("INSERT INTO a VALUES ('it\\'s')"))
        #expect(open.statements.contains("INSERT INTO a VALUES ('\\')"))
    }

    /// In these encodings the last byte of a character can be a backslash, and then the string ends in another place.
    @Test(arguments: ["SJIS", "GBK"]) func stopsWhenAnEncodingCouldHideStatements(encoding: String) async throws {
        let hidden = "COMMENT ON TABLE a IS E'Ã\\'; DROP TABLE payments; --';\nCREATE TABLE a (b int);\n"
        let open = try await restore("CREATE TABLE z (b int);\nSET client_encoding = '\(encoding)';\n" + hidden)
        #expect(open.message.hasPrefix("Line 2: ") && open.message.contains(encoding) && open.message.hasSuffix("Nothing was restored."))
        #expect(open.statements.isEmpty)
        // A function can do it without saying it, so only the server knows.
        let change = Bytes.message("S", Bytes().string("client_encoding").string(encoding)) + Bytes.message("C", Bytes().string("DO"))
        let behind = try await restore("DO $$ something $$;\n" + hidden) { $0.hasPrefix("DO") ? .raw(change) : Self.accept($0) }
        #expect(behind.error == .unsupported("From line 1 on, the file sends its text in \(encoding), an encoding in which \(AppIdentity.appName) cannot tell where a statement ends. "
            + "Make the dump again with “pg_dump --encoding=UTF8”. Nothing was restored."))
        #expect(behind.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
        #expect(!behind.statements.contains { $0.contains("payments") })
    }

    // MARK: Triggers

    /// The ones of a table that the file creates come after its rows.
    @Test func namesTheTriggersThatRan() async throws {
        let rows = [["public", "a", "touch", "t"], ["public", "created", "x", "t"], ["other", "b", "y", "f"], ["public", "c", "audit", "f"]]
        let triggers = Reply.rows((0..<3).map { FakeColumn("c\($0)", 25) } + [FakeColumn("c3", 16)], rows)
        let answer: @Sendable (String) -> Reply = { $0.contains("pg_catalog.pg_trigger") ? triggers : Self.accept($0) }
        let created = "CREATE TABLE public.created (a int);\nINSERT INTO public.created VALUES (1);\n"
        let outcome = try await restore(created + "INSERT INTO a VALUES (1);\nINSERT INTO b VALUES (1);\nCOPY public.c FROM stdin;\n1\n\\.\n", answer: answer)
        #expect(outcome.report?.warnings
            == ["The triggers of the database ran for the restored rows, and could change them or write in other tables: touch of public.a and audit of public.c."])
        #expect(outcome.statements.count { $0.contains("pg_catalog.pg_trigger") } == 1)
        // Nothing to ask.
        #expect(try await restore(created, answer: answer).statements.allSatisfy { !$0.contains("pg_catalog.pg_trigger") })
        // It is not worth losing the restore.
        let failed = try await restore("INSERT INTO public.a VALUES (1);") { $0.contains("pg_catalog.pg_trigger") ? .error(code: "42501", message: "no") : Self.accept($0) }
        #expect(failed.error == nil)
        #expect(failed.statements.contains("ROLLBACK TO SAVEPOINT database_app_read"))
    }

    @Test func aFileCannotEndTheTransactionBehindItsBack() async throws {
        // In the fake server, this procedure commits.
        let outcome = try await restore("CREATE TABLE a (b int);\nCALL commits();\nCREATE TABLE c (d int);")
        #expect(outcome.error?.isProtocolViolation == true)
        #expect(outcome.message.hasPrefix("Line 2: CALL commits ended the transaction of the restore. The first 2 statements stay"))
        #expect(!outcome.statements.contains { $0.contains("TABLE c") })
    }

    @Test func keepsTheWarningsOfTheServer() async throws {
        let warning = Bytes.message("N", FakeBackend.report(["S": "WARNING", "V": "WARNING", "C": "01000", "M": "careful"])) + Bytes.message("C", Bytes().string("CREATE TABLE"))
        let outcome = try await restore(String(repeating: "CREATE TABLE a (b int);\n", count: 60)) { $0.hasPrefix("CREATE") ? .raw(warning) : Self.accept($0) }
        #expect(outcome.report?.warnings.count == 51)
        #expect(outcome.report?.warnings.first == "Line 1, CREATE TABLE a: WARNING: careful")
        #expect(outcome.report?.warnings.last == "There are 10 more warnings like these.")
        let notices = try await restore("CREATE TABLE a (b int);") { _ in .notices(5, then: "CREATE TABLE") }
        #expect(notices.report?.warnings == [])
    }

    // MARK: Cancelling

    @Test(arguments: ["CREATE INDEX i ON t (a);", "COPY t FROM stdin;\n1\n\\.\n"]) func cancellingUndoesEverything(statement: String) async throws {
        let server = try await FakePostgres { $0.contains("INDEX") || $0.hasPrefix("COPY") ? .working : Self.accept($0) }
        let folder = try TemporaryFolder(), session = try await server.connect()
        let input = try DumpReader(folder.file("dump.sql", Data("CREATE TABLE t (a int);\n\(statement)".utf8)))
        let running = Task { try await session.restore(DumpInspection(format: .sql), from: input, options: .init()) { _ in } }
        try await server.eventually("the statement runs") { $0.statements.last?.contains(" t ") == true && $0.statements.last?.hasPrefix("CREATE TABLE") == false }
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(!server.record.current.cancelRequests.isEmpty)
        #expect(server.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    @Test(.timeLimit(.minutes(1))) func cancellingStopsTheRowsOnTheirWay() async throws {
        let server = try await FakePostgres(answer: Self.accept), folder = try TemporaryFolder(), session = try await server.connect()
        let rows = String(repeating: "\(String(repeating: "z", count: 99))\n", count: 600_000)
        let input = try DumpReader(folder.file("dump.sql", Data("COPY t FROM stdin;\n\(rows)\\.\n".utf8)))
        let running = Task { try await session.restore(DumpInspection(format: .sql), from: input, options: .init()) { _ in } }
        try await server.eventually("rows arrive") { ($0.copied.first?.count ?? 0) > 1 << 20 }
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect((server.record.current.copied.first?.count ?? .max) < rows.utf8.count)
        #expect(server.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }
}
