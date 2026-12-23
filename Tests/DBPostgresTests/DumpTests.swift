@testable import DBPostgres
import DBCore
import Foundation
import System
import Testing

/// What a dump asks for and what it tells. The tools are programs of the test, which only connect and say goodbye.
@Suite struct DumpTests {
    private struct Outcome {
        var report: DumpReport?
        var error: DBError?
        var tools: FakeTools
        var server: FakePostgres
        var arguments: [String] { tools.arguments() }
    }

    private static let working = """
        printf '%s\\n' "$@" > "$0.arguments"
        env > "$0.environment"
        pwd > "$0.folder"
        echo dump
        """

    private func dump(_ request: DumpRequest = DumpRequest(format: .postgresCustom), script: String = working, version: String = "17.5",
                      purpose: SessionPurpose = .agent(readOnly: true), settings: FakePostgres.Settings = .init(), progress: ProgressLog = ProgressLog(),
                      answer: @escaping @Sendable (String) -> Reply = FakeDumpCatalog.answer) async throws -> Outcome {
        let server = try await FakePostgres(settings, answer: answer), tools = try FakeTools(version: version, script: FakeTools.connected(script))
        let session = try await server.connect(purpose, tools: tools.tools)
        let file = try tools.folder.file()
        defer { try? file.close() }
        var outcome = Outcome(tools: tools, server: server)
        // If the tool does not start, nobody waits for it any more.
        let attending = Task { try await tools.attend() }
        defer { attending.cancel() }
        outcome.error = await dbError { outcome.report = try await session.dump(request, to: DumpWriter(file), progress: progress.handler) }
        return outcome
    }

    // MARK: What the tool gets

    @Test(arguments: [
        (DumpFormat.postgresCustom, DumpContent.structureAndData, ["--format=custom"]), (.sql, .structureAndData, ["--format=plain"]),
        (.postgresCustom, .structureOnly, ["--format=custom", "--schema-only"]), (.sql, .dataOnly, ["--format=plain", "--data-only"]),
    ]) func asksForWhatTheUserChose(format: DumpFormat, content: DumpContent, expected: [String]) async throws {
        let outcome = try await dump(DumpRequest(format: format, content: content))
        #expect(outcome.error == nil)
        #expect(outcome.arguments == expected + ["--verbose", "--no-password", "--host=/private/tmp/fake", "--port=5432", "--username=database", "--dbname=dbname='app'"])
    }

    @Test func theToolKnowsNothingAboutTheConnection() async throws {
        let outcome = try await dump()
        let environment = try #require(outcome.tools.folder.text("bin/pg_dump.environment"))
        for secret in ["ana", "s3cret-Pass", "127.0.0.1", "\(outcome.server.port)"] {
            #expect(!outcome.arguments.contains { $0.contains(secret) })
            #expect(!environment.contains(secret))
        }
        // The shell of the test adds the last three.
        let names = Set(environment.split(separator: "\n").map { String($0.prefix { $0 != "=" }) })
        #expect(names.isSubset(of: ["PATH", "HOME", "LC_ALL", "PGPASSFILE", "PGSERVICEFILE", "PGSYSCONFDIR", "PGSSLMODE", "PGGSSENCMODE", "PGCONNECT_TIMEOUT",
                                    "PWD", "SHLVL", "_"]))
        #expect(environment.contains("HOME=/var/empty\n"))
        #expect(outcome.tools.folder.text("bin/pg_dump.folder") == "/\n")
    }

    /// Otherwise it would be a connection string, which can name another server.
    @Test(arguments: [("host=evil.example.com", "dbname='host=evil.example.com'"), ("postgres://evil/x", "dbname='postgres://evil/x'"), ("it's\\", "dbname='it\\'s\\\\'")])
    func theNameOfADatabaseIsOnlyAName(name: String, expected: String) async throws {
        #expect(PostgresSession.connectionString(database: name) == expected)
    }

    @Test func quotesTheNamesOfTheTables() async throws {
        let odd = "we\"ird*?$ .Name"
        let request = DumpRequest(format: .postgresCustom, objects: [ObjectRef(schema: "My.Schema", name: odd), ObjectRef(name: "users")])
        let outcome = try await dump(request) { text in
            text.contains("RECURSIVE chosen") ? FakeCatalog.table([["My.Schema", odd, "r"], ["public", "users", "r"]]) : FakeDumpCatalog.answer(text)
        }
        #expect(outcome.arguments.dropFirst().prefix(3) == ["--strict-names", "--table=\"My.Schema\".\"we\"\"ird*?$ .Name\"", "--table=\"public\".\"users\""])
        #expect(outcome.report?.objects == 2)
    }

    @Test func keepsTheBytesOfADatabaseWithoutEncoding() async throws {
        var settings = FakePostgres.Settings()
        settings.parameters["server_encoding"] = "SQL_ASCII"
        #expect(try await dump(settings: settings).arguments.contains("--encoding=SQL_ASCII"))
    }

    // MARK: Reading only

    @Test func theSessionIsReadOnlyBeforeTheToolStarts() async throws {
        let outcome = try await dump(purpose: .interactive(readOnly: false))
        let statements = outcome.server.statements
        let start = try #require(statements.firstIndex(of: "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY"))
        #expect(statements[start + 1] == "SHOW default_transaction_read_only")
        #expect(statements.last == "DISCARD ALL")
        // Only a question to the catalog.
        #expect(statements[(start + 2)...].dropLast().allSatisfy { $0.hasPrefix("SELECT") })
    }

    @Test func doesNotStartWithoutThatGuarantee() async throws {
        let outcome = try await dump(purpose: .interactive(readOnly: false), settings: .init(enforcesReadOnly: false))
        #expect(outcome.error == .unsupported("The server does not enforce read-only transactions, so nothing was run."))
        #expect(outcome.arguments.isEmpty)
    }

    // MARK: What is not in the dump

    @Test func tellsWhatIsNotInTheDump() async throws {
        let whole = try await dump()
        #expect(whole.report?.warnings == ["Roles, tablespaces and other databases are not in the dump, because pg_dump copies one database."])
        #expect(whole.report?.objects == 1)
        #expect(whole.report?.bytes == 5)

        let some = try await dump(DumpRequest(format: .sql, objects: [ObjectRef(schema: "public", name: "users")]))
        #expect(some.report?.warnings.dropFirst() == [
            "Only the chosen tables and views are in the dump. What they use is not: schemas, types, functions, sequences, extensions and other tables.",
            "The large objects of the database are not in the dump, because pg_dump leaves them out when tables are chosen.",
        ])
        let structure = try await dump(DumpRequest(format: .sql, objects: [ObjectRef(schema: "public", name: "users")], content: .structureOnly))
        #expect(structure.report?.warnings.count == 2)
        #expect(structure.report?.items == nil)
    }

    @Test func tellsAboutTheRowsOfForeignTables() async throws {
        let outcome = try await dump { text in
            text.contains("count(CASE WHEN c.relkind") ? .rows([FakeColumn("a", 20), FakeColumn("b", 20), FakeColumn("c", 20)], [["5", "2", "2"]]) : FakeDumpCatalog.answer(text)
        }
        #expect(outcome.report?.objects == 5)
        #expect(outcome.report?.warnings.last == "The rows of 2 foreign tables are not in the dump, because they are in other servers.")
    }

    @Test func tellsWhichViewsAreNotInTheRows() async throws {
        let request = DumpRequest(format: .sql, objects: ["users", "seen", "totals"].map { ObjectRef(schema: "public", name: $0) }, content: .dataOnly)
        let outcome = try await dump(request) { text in
            text.hasPrefix("WITH RECURSIVE chosen") ? FakeCatalog.table([["public", "seen", "v"], ["public", "totals", "m"], ["public", "users", "r"]]) : FakeDumpCatalog.answer(text)
        }
        #expect(outcome.report?.warnings.dropFirst().prefix(2) == [
            "Only the rows of the chosen tables are in the dump.", "Not in the dump, because pg_dump does not copy the rows of a view: public.seen and public.totals.",
        ])
        var structure = request
        structure.content = .structureOnly
        let whole = try await dump(structure) { $0.hasPrefix("WITH RECURSIVE chosen") ? FakeCatalog.table(["users", "seen", "totals"].map { ["public", $0, "v"] }) : FakeDumpCatalog.answer($0) }
        #expect(whole.report?.warnings.contains { $0.contains("public.seen") } == false)
    }

    /// `pg_dump` leaves out what belongs to an extension, and says nothing.
    @Test(arguments: [DumpContent.structureAndData, .dataOnly, .structureOnly]) func refusesATableOfAnExtension(content: DumpContent) async throws {
        let request = DumpRequest(format: .sql, objects: [ObjectRef(schema: "pgmq", name: "q")], content: content)
        func answer(_ isOfTheUser: String) -> @Sendable (String) -> Reply {
            { text in
                guard text.hasPrefix("WITH RECURSIVE chosen") else { return FakeDumpCatalog.answer(text) }
                // The table itself is fine, and one of its partitions is not.
                return .rows((0..<4).map { FakeColumn("c\($0)", 25) } + [FakeColumn("c4", 16)], [["pgmq", "q", "p", nil, "f"], ["pgmq", "q_1", "r", "pg\nmq", isOfTheUser]])
            }
        }
        let lost = try await dump(request, answer: answer("f"))
        #expect(lost.error == .unsupported("“pgmq.q_1” belongs to the extension “pg mq”, and pg_dump leaves out what an extension creates. Take it out of the selection."))
        #expect(lost.arguments.isEmpty)

        let kept = try await dump(request, answer: answer("t"))
        if content == .structureOnly {
            #expect(kept.error == .unsupported("“pgmq.q_1” belongs to the extension “pg mq”, and pg_dump leaves out what an extension creates, except its rows. Take it out of the selection."))
        } else {
            #expect(kept.report?.warnings.contains(
                "Of pgmq.q_1, only the rows that the extension does not create by itself are in the dump, because the rest belongs to the extension.") == true)
        }
    }

    @Test func tellsWhichTablesOfExtensionsAreLost() async throws {
        let tables = FakeCatalog.table((0..<130).map { ["pgmq", "q_\($0)"] })
        func answer(_ filled: @escaping @Sendable (String) -> Reply) -> @Sendable (String) -> Reply {
            { text in
                if text.contains("WHERE EXISTS (SELECT 1 FROM ONLY") { return filled(text) }
                return text.contains("pg_catalog.pg_relation_size(c.oid) > 0") ? tables : FakeDumpCatalog.answer(text)
            }
        }
        let some = try await dump(answer: answer { text in
            .rows([FakeColumn("p", 23)], text.contains("\"pgmq\".\"q_0\"") ? [["2"], ["99"], ["100"], ["-1"]] : [["7"]])
        })
        #expect(some.report?.warnings.last
            == "These tables have rows and belong to an extension, so pg_dump leaves out their rows and their definition: pgmq.q_2, pgmq.q_99 and pgmq.q_107.")
        #expect(some.server.statements.count { $0.contains("WHERE EXISTS") } == 2)
        let empty = try await dump(answer: answer { _ in .rows([FakeColumn("p", 23)], []) })
        #expect(empty.report?.warnings.count == 1)
        // If nobody can look, they count as lost.
        let unknown = try await dump(answer: answer { _ in .error(code: "42501", message: "permission denied for table q_1") })
        #expect(unknown.report?.warnings.last?.hasSuffix(": \((0..<10).map { "pgmq.q_\($0)" }.joined(separator: ", ")) and 120 more.") == true)
    }

    @Test func tellsWhatIsOfTheDatabaseItself() async throws {
        func outcome(_ settings: String?, _ hasComment: String, _ hasPrivileges: String) async throws -> [String]? {
            try await dump { text in
                guard text.contains("pg_catalog.pg_db_role_setting") else { return FakeDumpCatalog.answer(text) }
                return .rows([FakeColumn("a", 25), FakeColumn("b", 16), FakeColumn("c", 16)], [[settings, hasComment, hasPrivileges]])
            }.report?.warnings
        }
        #expect(try await outcome("TimeZone\nsearch_path", "t", "t")?.last
            == "What belongs to the database itself is not restored with its tables: its settings (TimeZone, search_path), its comment and its privileges.")
        #expect(try await outcome(nil, "f", "t")?.last == "What belongs to the database itself is not restored with its tables: its privileges.")
        #expect(try await outcome(nil, "f", "f")?.count == 1)
    }

    @Test func passesOnTheWarningsOfTheTool() async throws {
        let outcome = try await dump(script: """
            echo 'pg_dump: warning: there are circular foreign-key constraints on this table:' >&2
            echo 'pg_dump: detail: employees' >&2
            echo dump
            """)
        #expect(outcome.report?.warnings.last == "there are circular foreign-key constraints on this table: employees")
    }

    // MARK: Failures

    @Test func aMissingTableStopsItBeforeTheTool() async throws {
        let outcome = try await dump(DumpRequest(format: .sql, objects: [ObjectRef(schema: "public", name: "users"), ObjectRef(schema: "public", name: "gone")]))
        #expect(outcome.error == .unsupported("“public.gone” does not exist."))
        #expect(outcome.arguments.isEmpty)
        #expect(try await dump(DumpRequest(format: .sql, objects: [])).error == .unsupported("Choose at least one table."))
        #expect(try await dump(DumpRequest(format: .mongoArchive)).error?.isUnsupported == true)
    }

    @Test func isOnlyForPostgreSQLItself() async throws {
        var settings = FakePostgres.Settings()
        settings.banner = "CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, built 2023/09/27, go1.19.10)"
        #expect(try await dump(settings: settings).error == .unsupported("pg_dump only copies PostgreSQL. For CockroachDB, use the backups of the service."))
    }

    @Test func needsAToolThatKnowsTheServer() async throws {
        let outcome = try await dump(version: "15.2")
        #expect(outcome.error == .unsupported("This needs pg_dump 16 or later, and the newest one on this Mac is 15.2. To install it, run “brew install postgresql@16” in Terminal."))
        #expect(outcome.server.statements.last?.contains("SET SESSION") == false)
    }

    @Test func tellsWhyTheToolFailed() async throws {
        let outcome = try await dump(script: """
            echo 'pg_dump: last built-in OID is 16383' >&2
            echo 'pg_dump: error: query failed: ERROR:  permission denied for table secrets' >&2
            echo 'pg_dump: detail: Query was: LOCK TABLE public.secrets IN ACCESS SHARE MODE' >&2
            echo partial; exit 1
            """)
        #expect(outcome.error?.serverError?.message == "pg_dump failed: query failed: ERROR: permission denied for table secrets.")
        #expect(outcome.report == nil)
    }

    @Test func aFullDiskIsNotAnErrorOfTheServer() async throws {
        let outcome = try await dump(script: "echo 'pg_dump: error: could not write to output file: No space left on device' >&2; exit 1")
        #expect(outcome.error == .file("There is not enough space on the disk."))
    }

    @Test func cutsWhatTheToolSays() async throws {
        let outcome = try await dump(script: """
            i=0; while [ $i -lt 200 ]; do printf 'pg_dump: error: %01000d\\n' $i >&2; i=$((i+1)); done
            exit 1
            """)
        let message = try #require(outcome.error?.serverError?.message)
        #expect(message.count < 8000)
        #expect(message.hasPrefix("pg_dump failed: 000"))
    }

    @Test func anEmptyFileIsNotADump() async throws {
        #expect(try await dump(script: "exit 0").error == .file("pg_dump said that it had finished, but the file has nothing."))
    }

    /// It could have been with somebody else, who took the place of the socket.
    @Test func aToolThatNeverConnectedDidNotCopyThis() async throws {
        let server = try await FakePostgres(answer: FakeDumpCatalog.answer), tools = try FakeTools(script: "echo dump")
        let session = try await server.connect(tools: tools.tools)
        #expect(await dbError { try await session.dump(DumpRequest(format: .sql), to: DumpWriter(tools.folder.file())) { _ in } }
            == .connection("pg_dump said that it had finished, but it never connected to \(AppIdentity.appName), so another program may have taken the place of the database."))
    }

    @Test func aToolThatCannotStartIsAnError() async throws {
        let server = try await FakePostgres(answer: FakeDumpCatalog.answer), tools = try FakeTools()
        // It answers with its version only once.
        try tools.folder.write("bin/pg_dump", Data("#!/bin/sh\necho 'pg_dump (PostgreSQL) 17.1'; rm \"$0\"\n".utf8), isExecutable: true)
        let session = try await server.connect(tools: tools.tools)
        let file = try tools.folder.file()
        #expect(await dbError { try await session.dump(DumpRequest(format: .sql), to: DumpWriter(file)) { _ in } }?.isUnsupported == true)
    }

    // MARK: Progress

    @Test func writesAfterWhatTheFileAlreadyHas() async throws {
        let server = try await FakePostgres(answer: FakeDumpCatalog.answer), tools = try FakeTools(script: FakeTools.connected("echo dump"))
        let session = try await server.connect(tools: tools.tools)
        let file = try tools.folder.file(), writer = DumpWriter(file)
        try writer.write("before\n")
        let attending = Task { try await tools.attend() }
        let report = try await session.dump(DumpRequest(format: .sql), to: writer) { _ in }
        try await attending.value
        #expect(report.bytes == 5)
        #expect(try file.contents == Data("before\ndump\n".utf8))
    }

    @Test func tellsWhereItIs() async throws {
        let progress = ProgressLog()
        let outcome = try await dump(script: """
            echo 'pg_dump: reading user-defined tables' >&2; sleep 0.5
            echo 'pg_dump: dumping contents of table "public.users"' >&2; echo half; sleep 0.5; echo done
            """, progress: progress)
        #expect(outcome.error == nil)
        let steps = progress.all
        #expect(steps.contains { $0.current == "Reading user-defined tables" && $0.bytes == 0 })
        #expect(steps.contains(DumpProgress(current: "public.users", completedObjects: 0, totalObjects: 1, bytes: 5)))
        #expect(steps.last == DumpProgress(current: "public.users", completedObjects: 1, totalObjects: 1, bytes: 10))
    }
}
