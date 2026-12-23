@testable import DBPostgres
import DBCore
import Foundation
import System
import Testing

/// `pg_dump` and `pg_restore` of PostgreSQL 17 themselves, against the fake server. They come through TCP, because no Unix socket can listen
/// in a sandbox; the rest of the way is the real one.
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/opt/postgresql@17/bin/pg_dump"), "PostgreSQL 17 is not installed"))
struct RealToolTests {
    private static let users = Data("1\tana\n2\t\\N\n".utf8)

    private func dump(_ request: DumpRequest, from server: FakePostgres, to file: FileDescriptor, progress: ProgressLog = ProgressLog()) async throws -> DumpReport {
        let session = try await server.connect(.agent(readOnly: true), tools: .real())
        return try await session.dump(request, to: DumpWriter(file), progress: progress.handler)
    }

    private func restore(_ archive: Data, into server: FakePostgres, _ options: RestoreOptions = .init(), progress: ProgressLog = ProgressLog()) async throws -> DumpReport {
        let folder = try TemporaryFolder(), file = try folder.file("archive", archive)
        defer { try? file.close() }
        let session = try await server.connect(tools: .real()), input = try DumpReader(file)
        let inspection = try await PostgresArchive.inspect(input, tools: .real())
        return try await session.restore(inspection, from: input, options: options, progress: progress.handler)
    }

    private static func accept(_ text: String) -> Reply {
        if text.hasPrefix("COPY") { return .copyRows() }
        if text.hasPrefix("SELECT") { return FakeDumpCatalog.answer(text) }
        return .command(text.split(separator: " ").first.map(String.init) ?? "")
    }

    // MARK: Dump

    @Test(.timeLimit(.minutes(1))) func dumpsToSQL() async throws {
        let server = try await FakePostgres(answer: FakeDumpCatalog.answer), folder = try TemporaryFolder(), file = try folder.file(), progress = ProgressLog()
        let report = try await dump(DumpRequest(format: .sql), from: server, to: file, progress: progress)
        let text = String(decoding: try file.contents, as: UTF8.self)
        #expect(text.contains("CREATE TABLE public.users (\n    id integer,\n    name text\n);"))
        #expect(text.contains("COPY public.users (id, name) FROM stdin;\n1\tana\n2\t\\N\n\\.\n"))
        #expect(text.contains("-- PostgreSQL database dump complete"))
        #expect(report == DumpReport(objects: 1, items: 2, bytes: Int64(text.utf8.count), warnings: [
            "Roles, tablespaces and other databases are not in the dump, because pg_dump copies one database.",
        ]))
        #expect(progress.all.last?.current == "public.users")
        // One connection, in a snapshot, and left as it was.
        #expect(server.record.current.startups.count == 1)
        #expect(server.statements.contains("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY"))
        #expect(server.statements.suffix(2) == ["ROLLBACK", "DISCARD ALL"])
    }

    /// The whole way there and back.
    @Test(.timeLimit(.minutes(1))) func anArchiveComesBackAsItWas() async throws {
        let source = try await FakePostgres(answer: FakeDumpCatalog.answer), folder = try TemporaryFolder(), file = try folder.file()
        let report = try await dump(DumpRequest(format: .postgresCustom), from: source, to: file)
        #expect(report.items == 2)

        let input = try DumpReader(file)
        #expect(try PostgresArchive.isArchive(input))
        let inspection = try await PostgresArchive.inspect(input, tools: .real())
        #expect(inspection == DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 16.2", database: "app", objects: ["public.users"]))

        let target = try await FakePostgres(answer: Self.accept)
        let session = try await target.connect(tools: .real())
        let restored = try await session.restore(inspection, from: input, options: .init()) { _ in }
        #expect(restored == DumpReport(objects: 1, items: 2, bytes: input.size, warnings: ["Owners and privileges were not restored."]))
        #expect(target.record.current.copied == [Self.users])
        #expect(target.statements.contains { $0.hasPrefix("CREATE TABLE public.users") })
        #expect(!target.statements.contains { $0.contains("OWNER TO") })
    }

    @Test(.timeLimit(.minutes(1))) func readsTheNamesAsTheyAre() async throws {
        let server = try await FakePostgres { text in
            text.contains("RECURSIVE chosen") ? FakeCatalog.table([["My.Schema", "we\"ird*?$", "r"]]) : FakeDumpCatalog.answer(text)
        }
        let folder = try TemporaryFolder(), file = try folder.file()
        let request = DumpRequest(format: .postgresCustom, objects: [ObjectRef(schema: "My.Schema", name: "we\"ird*?$")])
        let error = await dbError { try await dump(request, from: server, to: file) }
        #expect(error?.serverError?.message.contains("no matching tables were found") == true)
        // What the tool understood: every character is only itself.
        let search = try #require(server.statements.first { $0.contains("pg_catalog.~") })
        #expect(search.contains(#"E'^(we"ird\\*\\?\\$)$'"#))
        #expect(search.contains(#"E'^(My\\.Schema)$'"#))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingStopsPgDumpAndTheServer() async throws {
        let server = try await FakePostgres { $0.hasPrefix("COPY") ? .working : FakeDumpCatalog.answer($0) }
        let folder = try TemporaryFolder(), file = try folder.file()
        let running = Task { try await dump(DumpRequest(format: .sql), from: server, to: file) }
        try await server.eventually("the copy runs") { $0.statements.last?.hasPrefix("COPY") == true }
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(!server.record.current.cancelRequests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anErrorOfTheServerIsTheReason() async throws {
        let server = try await FakePostgres { text in
            text.hasPrefix("LOCK") ? .error(code: "42501", message: "permission denied for table users", extra: ["H": "Ask someone."]) : FakeDumpCatalog.answer(text)
        }
        let folder = try TemporaryFolder(), file = try folder.file()
        let error = await dbError { try await dump(DumpRequest(format: .sql), from: server, to: file) }?.serverError
        #expect(error?.message == "permission denied for table users.")
        #expect(error?.code == "42501")
        #expect(error?.hint == "Ask someone.")
    }

    // MARK: Restore

    @Test(.timeLimit(.minutes(1))) func restoresInOneTransaction() async throws {
        let server = try await FakePostgres(answer: Self.accept), progress = ProgressLog()
        let report = try await restore(FakeArchive.shop.data, into: server, progress: progress)
        #expect(report.objects == 3)
        #expect(report.items == 3)
        #expect(server.record.current.copied == [Data("1\n2\n".utf8), Data("3\n".utf8)])
        let statements = server.statements
        let start = try #require(statements.firstIndex(of: "BEGIN")), end = try #require(statements.lastIndex(of: "COMMIT"))
        let work = statements[start...end]
        #expect(work.count { $0 == "COMMIT" } == 1)
        for prefix in ["CREATE TABLE public.users", "COPY public.users (id) FROM stdin", "CREATE VIEW public.\"active users\""] {
            #expect(work.contains { $0.hasPrefix(prefix) }, "\(prefix)")
        }
        // This server is a 16, which does not know what pg_restore 17 asks for.
        #expect(!statements.contains { $0.contains("transaction_timeout = 0") && !$0.contains("idle") })
        #expect(!statements.contains { $0.hasPrefix("GRANT") || $0.hasPrefix("DROP") || $0.contains("OWNER TO") })
        #expect(progress.all.last?.bytes == progress.all.last?.totalBytes)
    }

    @Test(.timeLimit(.minutes(1))) func replacesAndKeepsOwnersWhenAsked() async throws {
        let server = try await FakePostgres(answer: Self.accept)
        let report = try await restore(FakeArchive.shop.data, into: server, .init(replacesExisting: true, skipsOwnership: false))
        #expect(report.warnings.isEmpty)
        #expect(server.statements.contains("DROP TABLE IF EXISTS public.users"))
        #expect(server.statements.contains("GRANT SELECT ON TABLE public.users TO reader"))
        #expect(server.statements.contains("ALTER TABLE public.users OWNER TO ana"))
    }

    @Test(.timeLimit(.minutes(1))) func undoesEverythingAfterAnError() async throws {
        let server = try await FakePostgres { text in
            text.hasPrefix("CREATE VIEW") ? .error(code: "42P01", message: "relation \"x\" does not exist", extra: ["P": "10"]) : Self.accept(text)
        }
        let error = await dbError { try await restore(FakeArchive.shop.data, into: server) }?.serverError
        #expect(error?.message == "relation \"x\" does not exist. Nothing was restored.")
        #expect(error?.code == "42P01")
        #expect(error?.detail?.contains("It was restoring VIEW") == true)
        #expect(error?.hint == "The dump comes from PostgreSQL 17, which is newer than this server (16).")
        #expect(!server.statements.contains("COMMIT"))
    }

    @Test(.timeLimit(.minutes(1))) func aRowThatTheServerRefusesIsTheReason() async throws {
        let server = try await FakePostgres { text in
            text.hasPrefix("COPY") ? .copyRows(failsAfter: 0, message: "invalid input syntax for type integer: \"1\"", context: "COPY users, line 1, column id: \"1\"") : Self.accept(text)
        }
        let error = await dbError { try await restore(FakeArchive.shop.data, into: server) }?.serverError
        #expect(error?.message == "invalid input syntax for type integer: \"1\". Nothing was restored.")
        #expect(error?.detail?.contains("COPY users, line 1, column id") == true)
    }

    @Test(.timeLimit(.minutes(1))) func neverRunsAProgram() async throws {
        var archive = FakeArchive.shop
        for index in archive.entries.indices where archive.entries[index].kind == "TABLE DATA" { archive.entries[index].copy = "COPY public.users FROM PROGRAM 'id';\n" }
        let server = try await FakePostgres(answer: Self.accept)
        let error = await dbError { try await restore(archive.data, into: server) }
        #expect(error == .unsupported("The archive has something else among the rows of its tables. COPY … PROGRAM runs a program on the server, which is not allowed in a restore."))
        #expect(!server.statements.contains { $0.contains("PROGRAM") || $0 == "BEGIN" })
    }

    @Test(.timeLimit(.minutes(1))) func doesNotSayWhatItDoesNotKnow() async throws {
        let lost = try await FakePostgres(.init(commit: .hangUp), answer: Self.accept)
        #expect(await dbError { try await restore(FakeArchive.shop.data, into: lost) }
            == .outcomeUnknown("The connection dropped before the server confirmed the restore. Either everything was restored, or nothing."))
        // A constraint that waits for the end.
        let late = try await FakePostgres(.init(commit: .error(code: "23503", message: "insert or update on table violates a foreign key")), answer: Self.accept)
        let refused = await dbError { try await restore(FakeArchive.shop.data, into: late) }
        #expect(refused?.serverError?.message == "insert or update on table violates a foreign key. Nothing was restored.")
    }

    @Test(.timeLimit(.minutes(1))) func cancellingStopsPgRestoreAndTheServer() async throws {
        let server = try await FakePostgres { $0.hasPrefix("CREATE VIEW") ? .working : Self.accept($0) }
        let running = Task { try await restore(FakeArchive.shop.data, into: server) }
        try await server.eventually("the view is being created") { $0.statements.last?.hasPrefix("CREATE VIEW") == true }
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(!server.record.current.cancelRequests.isEmpty)
        #expect(!server.statements.contains("COMMIT"))
    }

    // MARK: Inspection

    @Test func tellsWhatAnArchiveHas() async throws {
        let folder = try TemporaryFolder(), file = try folder.file("archive", FakeArchive.shop.data)
        let input = try DumpReader(file)
        input.seek(to: 3)
        let inspection = try await PostgresArchive.inspect(input, tools: .real())
        #expect(inspection == DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.4", database: "shop",
                                             objects: ["public.users", "public.orders", "public.active users"]))
        #expect(input.offset == 3)
    }

    @Test func tellsWhatIsNotUsual() async throws {
        var archive = FakeArchive.shop
        archive.entries += [
            FakeArchive.Entry(kind: "FUNCTION", name: "run()", definition: "CREATE FUNCTION public.run() RETURNS text LANGUAGE plpython3u AS $$ import os $$;\n"),
            FakeArchive.Entry(kind: "INDEX", name: "slow", definition: "CREATE INDEX CONCURRENTLY slow ON public.users (id);\n"),
        ]
        let folder = try TemporaryFolder(), file = try folder.file("archive", archive.data)
        let warnings = try await PostgresArchive.inspect(DumpReader(file), tools: .real()).warnings
        #expect(warnings == [
            "CREATE FUNCTION public.run uses the language plpython3u, which can do anything on the server.",
            "CREATE INDEX slow does not work inside a transaction, so the restore will fail.",
        ])
    }

    /// `pg_restore` can still restore it.
    @Test func tellsWhenItCannotReadTheStatements() async throws {
        var archive = FakeArchive.shop
        archive.entries.append(FakeArchive.Entry(kind: "VIEW", name: "other", definition: "CREATE VIEW public.other AS\n SELECT 'a@o';\n"))
        // In LATIN1, an “ñ”.
        let data = Data(archive.data.map { $0 == UInt8(ascii: "@") ? 0xF1 : $0 })
        let folder = try TemporaryFolder(), file = try folder.file("archive", data)
        let inspection = try await PostgresArchive.inspect(DumpReader(file), tools: .real())
        #expect(inspection.objects == ["public.users", "public.orders"])
        #expect(inspection.isDestructive)
        #expect(inspection.warnings.count == 1)
        #expect(inspection.warnings.first?.contains("cannot read the statements of the archive") == true)
    }

    @Test func aToolThatHangsCanBeStopped() async throws {
        let tools = try FakeTools(), file = try tools.folder.file("archive", FakeArchive.shop.data)
        let running = Task { try await PostgresArchive.inspect(DumpReader(file), tools: tools.tools) }
        let process = try await tools.process(of: "pg_restore")
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(kill(process, 0) == -1)
        #expect(tools.arguments(of: "pg_restore") == ["--format=custom", "--create", "--list"])
    }

    @Test func aNewerArchiveNeedsANewerTool() async throws {
        let folder = try TemporaryFolder(), file = try folder.file("archive", FakeArchive(format: 19, entries: FakeArchive.preamble).data)
        let error = await dbError { try await PostgresArchive.inspect(DumpReader(file), tools: .real()) }
        #expect(error?.isUnsupported == true)
        #expect(error?.localizedDescription.contains("Install a newer PostgreSQL.") == true)
    }

    @Test func otherFilesAreNotArchives() async throws {
        let folder = try TemporaryFolder()
        for (name, data) in [("empty", Data()), ("sql", Data("SELECT 1;".utf8)), ("short", Data("PGD".utf8))] {
            let input = try DumpReader(folder.file(name, data))
            #expect(try !PostgresArchive.isArchive(input))
            #expect(await dbError { try await PostgresArchive.inspect(input, tools: .real()) } == .file("The file is not an archive of pg_dump."))
        }
        // The tar format has the same header inside, with a 3.
        var tar = FakeArchive.shop.data
        tar[10] = 3
        #expect(await dbError { try await PostgresArchive.inspect(DumpReader(folder.file("tar", tar)), tools: .real()) }?.isUnsupported == true)
    }

    /// Whatever the file has, there is an answer.
    @Test(.timeLimit(.minutes(1))) func brokenArchivesAreErrors() async throws {
        let whole = FakeArchive.shop.data, folder = try TemporaryFolder(), tools = try DBPostgres.PostgresTools.real()
        let firstRow = try #require(whole.range(of: Data("1\n2\n".utf8))).lowerBound
        try await withThrowingTaskGroup(of: Void.self) { group in
            for step in 0..<24 {
                let isCut = step < 12
                var data = isCut ? Data(whole.prefix(11 + step * (firstRow - 20) / 12)) : whole
                if !isCut { for index in stride(from: 11 + step, to: firstRow, by: 37 + step) { data[index] ^= UInt8(0x81 + step) } }
                let file = try folder.file("broken-\(step)", data)
                group.addTask {
                    let error = await dbError { try await PostgresArchive.inspect(DumpReader(file), tools: tools) }
                    if isCut { #expect(error != nil, "cut at \(data.count)") }
                }
            }
            try await group.waitForAll()
        }
    }
}
