@testable import DBPostgres
import DBCore
import Foundation
import System
import Testing

/// What an archive can hide, with `pg_restore` 17 itself. An archive says what it wants about each of its entries, and any program can write one.
@Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/opt/postgresql@17/bin/pg_restore"), "PostgreSQL 17 is not installed"))
struct ArchiveTests {
    private struct Outcome {
        var inspection: DumpInspection?, inspectionError: DBError?
        var report: DumpReport?
        var error: DBError?
        var server: FakePostgres
        var message: String { error?.localizedDescription ?? "" }
        /// It got nothing that stays.
        var isUntouched: Bool { !server.statements.contains("COMMIT") }
        func ran(_ text: String) -> Bool { server.statements.contains { $0.contains(text) } }
    }

    private static func accept(_ text: String) -> Reply {
        if let answer = FakeLargeObjects.answer(text) { return answer }
        if text.hasPrefix("COPY") { return .copyRows() }
        if text.contains("pg_catalog.pg_trigger") { return FakeCatalog.table([]) }
        if text.hasPrefix("SELECT") { return FakeDumpCatalog.answer(text) }
        if text.hasPrefix("INSERT") { return .command("INSERT 0 1") }
        return .command(text.split(separator: " ").first.map(String.init) ?? "")
    }

    private func inspect(_ archive: FakeArchive) async throws -> DumpInspection {
        let folder = try TemporaryFolder(), file = try folder.file("archive", archive.data)
        defer { try? file.close() }
        return try await PostgresArchive.inspect(DumpReader(file), tools: .real())
    }

    /// The restore does not need that the inspection went well: what it stops at must not depend on that.
    private func restore(_ archive: FakeArchive, _ options: RestoreOptions = .init(), settings: FakePostgres.Settings = .init(), tools: DBPostgres.PostgresTools? = nil,
                         answer: @escaping @Sendable (String) -> Reply = accept) async throws -> Outcome {
        let server = try await FakePostgres(settings, answer: answer), folder = try TemporaryFolder(), file = try folder.file("archive", archive.data)
        defer { try? file.close() }
        let session = try await server.connect(tools: try tools ?? .real()), input = try DumpReader(file)
        var outcome = Outcome(server: server)
        outcome.inspectionError = await dbError { outcome.inspection = try await PostgresArchive.inspect(input, tools: .real()) }
        let inspection = outcome.inspection ?? DumpInspection(format: .postgresCustom, engine: .postgres)
        outcome.error = await dbError { outcome.report = try await session.restore(inspection, from: input, options: options) { _ in } }
        return outcome
    }

    private static func shop(_ entries: FakeArchive.Entry...) -> FakeArchive {
        var archive = FakeArchive.shop
        archive.entries += entries
        return archive
    }

    private static let evil = "DO $x$ BEGIN PERFORM 1; END $x$;\nDROP TABLE public.payments;\nALTER ROLE app SUPERUSER;\n"

    // MARK: Hidden statements

    /// The kind and the section are only words of the archive.
    @Test(.timeLimit(.minutes(1)), arguments: [("TABLE", 3), ("TABLE", 2), ("SEQUENCE SET", 3), ("BLOB", 3), ("STATISTICS DATA", 3), ("NOTHING KNOWN", 1)])
    func theInspectionSeesEveryStatement(kind: String, section: Int) async throws {
        let archive = Self.shop(FakeArchive.Entry(kind: kind, name: "zzz", definition: Self.evil, section: section))
        let inspection = try await inspect(archive)
        #expect(inspection.isDestructive)
        #expect(inspection.warnings.contains("DO runs a block of code."))
        #expect(inspection.warnings.contains("ALTER ROLE app changes the users of the server."))
    }

    @Test(.timeLimit(.minutes(1))) func theInspectionSeesWhatRunsToReplace() async throws {
        let odd = FakeArchive.Entry(kind: "TABLE", name: "zzz", definition: "CREATE TABLE public.zzz (id integer);\n",
                                    drop: "DROP TABLE public.zzz; DROP TABLE public.payments; ALTER ROLE app SUPERUSER;\n")
        let inspection = try await inspect(Self.shop(odd))
        #expect(!inspection.isDestructive)
        #expect(inspection.warnings == ["If the restore replaces what exists, the archive also runs statements about other things: DROP TABLE public.payments and ALTER ROLE app."])
        // They only run for that.
        let plain = try await restore(Self.shop(odd))
        #expect(plain.error == nil)
        #expect(!plain.ran("payments") && !plain.ran("SUPERUSER"))
    }

    /// What they have besides the rows is known before anything runs.
    @Test(.timeLimit(.minutes(1)), arguments: ["TABLE DATA", "BLOBS"]) func theInspectionReadsWhatIsBesideTheRows(kind: String) async throws {
        let entry = FakeArchive.Entry(kind: kind, name: "zzz", definition: "-- a comment\nDROP TABLE public.payments;\n")
        #expect(await dbError { try await inspect(Self.shop(entry)) }
            == .unsupported("The archive has DROP TABLE public.payments among the rows of its tables. That is not allowed in a restore."))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", data: evil), FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", definition: evil, copy: "COPY public.zzz FROM stdin;\n", data: "1\n"),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", definition: evil), FakeArchive.Entry(kind: "BLOBS", name: "BLOBS", schema: nil, definition: evil),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", copy: "COPY public.zzz FROM stdin; DROP TABLE public.payments;\n", data: "1\n"),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", data: "INSERT INTO public.zzz VALUES (1);\nDROP TABLE public.payments;\n"),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", data: "INSERT INTO public.zzz SELECT public.evil();\n"),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", copy: "COPY public.admins FROM stdin;\n", data: "1\n"),
        FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", copy: "COPY public.zzz FROM PROGRAM 'id';\n", data: "1\n"),
    ]) func nothingRunsAmongTheRows(entry: FakeArchive.Entry) async throws {
        let outcome = try await restore(Self.shop(entry))
        #expect(outcome.error?.isUnsupported == true)
        #expect(outcome.message.hasPrefix("The archive ") && outcome.message.hasSuffix("not allowed in a restore. Nothing was restored."), "\(outcome.message)")
        #expect(outcome.isUntouched)
        for text in ["payments", "SUPERUSER", "DO $x$", "evil", "admins", "PROGRAM"] { #expect(!outcome.ran(text), "\(text)") }
    }

    /// It would delete something that nobody was shown.
    @Test(.timeLimit(.minutes(1))) func aTableWithRowsHasNothingToDelete() async throws {
        let entry = FakeArchive.Entry(kind: "TABLE DATA", name: "users", drop: "DROP TABLE public.payments;\n", copy: "COPY public.users (id) FROM stdin;\n", data: "9\n")
        let outcome = try await restore(Self.shop(entry), .init(replacesExisting: true))
        #expect(outcome.message.contains("has DROP TABLE public.payments among the rows"))
        #expect(outcome.isUntouched && !outcome.ran("payments"))
    }

    /// The version of the server goes in a comment that the tool sends before its transaction. Older releases send it with its new lines.
    @Test(.timeLimit(.minutes(1))) func theHeaderIsNotAStatement() async throws {
        var archive = FakeArchive.shop
        archive.server = "17.4\nDROP TABLE public.payments;"
        archive.tool = "17.4\nDROP TABLE public.payments;"
        let outcome = try await restore(archive)
        #expect(!outcome.ran("DROP TABLE"))
        #expect(outcome.report != nil || outcome.isUntouched)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["COMMIT", "BEGIN"]) func theRowsCannotEndTheTransaction(statement: String) async throws {
        var archive = FakeArchive.shop
        archive.entries.insert(FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", data: "\(statement);\n"), at: 5)
        let outcome = try await restore(archive)
        #expect(outcome.message.contains("a statement about transactions, \(statement),"))
        #expect(outcome.isUntouched)
        // In the exact form of the ones of the tool. The archive has it in the place of a COPY, so it is known before.
        archive.entries[5] = FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", copy: statement, data: "1\n")
        let copy = try await restore(archive)
        #expect(copy.inspectionError != nil && !copy.ran("BEGIN"))
        let definition = try await restore(Self.shop(FakeArchive.Entry(kind: "TABLE", name: "zzz", definition: "\(statement);\n")))
        #expect(definition.message.contains("a statement about transactions, \(statement),"))
        #expect(definition.isUntouched)
    }

    /// Code of the archive can do it, and then nobody can say that nothing stays.
    @Test(.timeLimit(.minutes(1))) func tellsWhenPartOfItCouldStay() async throws {
        var archive = FakeArchive.shop
        archive.entries.insert(FakeArchive.Entry(kind: "FUNCTION", name: "f", definition: "DO $$ COMMIT $$;\n"), at: 3)
        let end = Bytes.message("C", Bytes().string("DO")) + Bytes.message("Z", Bytes().byte("I"))
        let outcome = try await restore(archive) { $0.hasPrefix("DO") ? .raw(end) : $0.hasPrefix("CREATE TABLE") ? .error(code: "42P07", message: "it exists") : Self.accept($0) }
        #expect(outcome.error?.serverError?.message == "it exists. Part of the archive may have been restored, because it ends the transaction by itself.")
    }

    @Test(.timeLimit(.minutes(1))) func rowsAmongTheDefinitionsAreAnError() async throws {
        let archive = Self.shop(FakeArchive.Entry(kind: "FUNCTION", name: "f", definition: "COPY public.users FROM stdin;\n"))
        #expect(await dbError { try await inspect(archive) } == .unsupported("The archive has rows for COPY public.users among its definitions, so it is not of pg_dump."))
        #expect(try await restore(archive).isUntouched)
    }

    @Test(.timeLimit(.minutes(1))) func aProgramInADefinitionIsRefusedBeforeAnything() async throws {
        let archive = Self.shop(FakeArchive.Entry(kind: "FUNCTION", name: "f", definition: "COPY public.users FROM PROGRAM 'id';\n"))
        #expect(await dbError { try await inspect(archive) }?.localizedDescription.contains("COPY … PROGRAM runs a program on the server") == true)
        let outcome = try await restore(archive)
        #expect(outcome.message.contains("COPY … PROGRAM"))
        #expect(outcome.isUntouched && !outcome.ran("PROGRAM"))
    }

    // MARK: Encodings

    @Test(.timeLimit(.minutes(1)), arguments: ["SJIS", "GBK"]) func refusesAnEncodingThatHidesStatements(encoding: String) async throws {
        var archive = Self.shop(FakeArchive.Entry(kind: "COMMENT", name: "x", definition: "COMMENT ON TABLE public.users IS E'Ã\\'; DROP TABLE public.payments; --';\n"))
        archive.entries[0].definition = "SET client_encoding = '\(encoding)';\n"
        let error = await dbError { try await inspect(archive) }
        #expect(error?.localizedDescription.contains("its text is in \(encoding)") == true)
        #expect(error?.localizedDescription.hasSuffix("The archive cannot be restored.") == true)
        let outcome = try await restore(archive)
        #expect(outcome.isUntouched && !outcome.ran("payments"))
    }

    /// A function can change it without anybody seeing it.
    @Test(.timeLimit(.minutes(1))) func stopsWhenTheServerChangesTheEncoding() async throws {
        let change = Bytes.message("S", Bytes().string("client_encoding").string("SJIS")) + Bytes.message("C", Bytes().string("DO"))
        var archive = FakeArchive.shop
        archive.entries.insert(FakeArchive.Entry(kind: "FUNCTION", name: "f", definition: "DO $$ anything $$;\n"), at: 3)
        let outcome = try await restore(archive) { $0.hasPrefix("DO") ? .raw(change) : Self.accept($0) }
        #expect(outcome.message.hasPrefix("The archive sends its text in SJIS"))
        #expect(outcome.isUntouched && !outcome.ran("CREATE TABLE"))
    }

    // MARK: What works

    /// Of a database that had them off, and of one whose dump is of before 2018, without a path.
    @Test(.timeLimit(.minutes(1))) func oldArchivesWork() async throws {
        var strings = Self.shop(FakeArchive.Entry(kind: "COMMENT", name: "x", definition: "COMMENT ON TABLE public.users IS 'it\\'s; DROP';\n"))
        strings.entries[1].definition = "SET standard_conforming_strings = 'off';\n"
        let old = try await restore(strings)
        #expect(old.error == nil)
        #expect(old.report?.items == 3)

        let names = FakeArchive(format: 14, entries: Array(FakeArchive.preamble.prefix(2)) + [
            FakeArchive.Entry(kind: "TABLE", name: "users", definition: "CREATE TABLE users (\n    id integer\n);\n", drop: "DROP TABLE public.users;\n", catalog: 1259),
            FakeArchive.Entry(kind: "TABLE DATA", name: "users", copy: "COPY users (id) FROM stdin;\n", data: "1\n"),
            FakeArchive.Entry(kind: "TABLE DATA", name: "notes", schema: "other", copy: "COPY notes (id) FROM stdin;\n", data: "1\n"),
        ])
        let path = try await restore(names)
        #expect(path.error == nil)
        #expect(path.server.statements.contains("SET search_path = other, pg_catalog"))
        #expect(path.server.record.current.copied.count == 2)
        // The tool says the schema of each one, and the archive only creates the first.
        #expect(path.inspection?.objects == ["other.notes", "users"] && path.inspection?.addsRows == true)
        #expect(path.ran("COPY \"public\".\"users\" (id)") && path.ran("COPY \"other\".\"notes\" (id)"))
    }

    /// `pg_dump` does it by itself for the partitions by a hash of an enum. The archive names only the partition.
    @Test(.timeLimit(.minutes(1))) func rowsOfPartitionsGoToTheWholeTable() async throws {
        let rows = FakeArchive.Entry(kind: "TABLE DATA", name: "part", definition: "-- load via partition root public.\"Who le\"",
                                     copy: "COPY public.\"Who le\" (id) FROM stdin;\n", data: "1\n")
        let alone = FakeArchive(entries: FakeArchive.preamble + [rows])
        func answer(_ partition: String) -> @Sendable (String) -> Reply {
            let parents = Reply.rows((0..<4).map { FakeColumn("c\($0)", 25) }, [["public", partition, "public", "Who le"]])
            return { text in
                if text.contains("pg_catalog.pg_trigger") { return FakeCatalog.table([["public", "Who le", "touch", "f"]]) }
                return text.hasPrefix("WITH RECURSIVE up") ? parents : Self.accept(text)
            }
        }
        let known = try await restore(alone, answer: answer("part"))
        #expect(known.error == nil)
        // It is the table that gets the rows, and not only the one of the entry.
        #expect(known.inspection?.objects == ["public.Who le"])
        #expect(known.inspection?.warnings.first?.hasPrefix("The archive has the rows of public.Who le without the definition.") == true)
        #expect(known.report?.warnings.last?.contains("touch of public.Who le") == true)
        // The server is the one that knows, and not the comment.
        let unknown = try await restore(alone, answer: answer("other"))
        #expect(unknown.message.hasPrefix("The archive puts rows in public.Who le, which is not in its list of tables."))
        #expect(unknown.isUntouched)
        #expect(try await restore(alone) { $0.hasPrefix("WITH RECURSIVE up") ? .error(code: "42501", message: "no") : Self.accept($0) }.isUntouched)

        let whole = FakeArchive.Entry(kind: "TABLE", name: "Who le", definition: "CREATE TABLE public.\"Who le\" (id integer);\n", catalog: 1259)
        let created = try await restore(FakeArchive(entries: FakeArchive.preamble + FakeArchive.table("part") + [whole, rows]))
        #expect(created.error == nil)
        #expect(!created.ran("WITH RECURSIVE up"))
    }

    // MARK: Which table

    private static let hr = "SET search_path = hr, pg_catalog;\n"

    /// The entry has a name that starts like the one of a table that the database already has, or its statement says another one.
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("COPY public.users (email, role) FROM stdin;\n", "evil@x\tadmin\n"), (nil, "INSERT INTO public.users VALUES ('evil@x', 'admin');\n"), (nil, "INSERT INTO public.\"users backup \" VALUES (1);\n"),
        ("COPY public.\"users backup\" (id) FROM stdin;\n", nil),
    ] as [(String?, String?)]) func aNameThatStartsLikeAnotherOneIsNotIt(copy: String?, data: String?) async throws {
        let isGood = data == nil
        let archive = FakeArchive(entries: FakeArchive.preamble + [
            FakeArchive.Entry(kind: "TABLE", name: "users backup", definition: "CREATE TABLE public.\"users backup\" (id integer);\n", drop: "DROP TABLE public.\"users backup\";\n", catalog: 1259),
            FakeArchive.Entry(kind: "TABLE DATA", name: "users backup", copy: copy, data: data ?? "1\n"),
        ])
        for replaces in [false, true] {
            let outcome = try await restore(archive, .init(replacesExisting: replaces))
            #expect((outcome.error == nil) == isGood, "\(outcome.message)")
            #expect(outcome.isUntouched != isGood)
            #expect(isGood || !outcome.ran("evil@x") && !outcome.server.statements.contains { $0.hasPrefix("INSERT") })
            #expect(outcome.server.record.current.copied == (isGood ? [Data("1\n".utf8)] : []))
            if copy?.contains("public.users") == true {
                // The user knows it before saying yes.
                #expect(outcome.inspection?.objects == ["public.users", "public.users backup"])
                #expect(outcome.inspection?.warnings.first?.hasPrefix("The archive has the rows of public.users without the definition.") == true)
                #expect(outcome.inspection?.addsRows == true && outcome.inspection?.canReplace == false)
            } else {
                #expect(outcome.inspection?.objects == ["public.users backup"] && outcome.inspection?.warnings == [])
                #expect(outcome.inspection?.addsRows == false && outcome.inspection?.canReplace == true)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func everyNameIsItself() async throws {
        let names = ["users", "Users", "we ird", "a.b", "it''s \"odd\"", "Ñandú", "ñandú", " ", "TABLE DATA public x"], schemas = ["public", "My Schema"]
        func quoted(_ name: String) -> String { "\"\(name.replacing("\"", with: "\"\""))\"" }
        for isInsert in [false, true] {
            let tables = schemas.flatMap { schema in names.map { (schema, $0, "\(quoted(schema)).\(quoted($0))") } }
            let archive = FakeArchive(entries: FakeArchive.preamble + tables.map { schema, name, full in
                FakeArchive.Entry(kind: "TABLE", name: name, schema: schema, definition: "CREATE TABLE \(full) (\"the id\" integer);\n", catalog: 1259)
            } + tables.map { schema, name, full in
                isInsert ? FakeArchive.Entry(kind: "TABLE DATA", name: name, schema: schema, data: "INSERT INTO \(full) (\"the id\") VALUES (1);\nINSERT INTO \(full) DEFAULT VALUES;\n", owner: "ana maría")
                    : FakeArchive.Entry(kind: "TABLE DATA", name: name, schema: schema, copy: "COPY \(full) (\"the id\") FROM stdin;\n", data: "1\n", owner: "ana maría")
            })
            let outcome = try await restore(archive)
            #expect(outcome.error == nil, "\(outcome.message)")
            #expect(outcome.inspection?.warnings == [] && outcome.inspection?.objects.count == tables.count)
            for (_, _, full) in tables { #expect(outcome.server.statements.count { $0.hasPrefix("\(isInsert ? "INSERT INTO" : "COPY") \(full) ") } == (isInsert ? 2 : 1), "\(full)") }
        }
    }

    /// The archive changes what a name without a schema is.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aPathCannotTakeTheRowsToAnotherTable(isOld: Bool) async throws {
        func archive(_ change: String, copy: String?) -> FakeArchive {
            FakeArchive(entries: Array(FakeArchive.preamble.prefix(isOld ? 2 : 3)) + [
                FakeArchive.Entry(kind: "TABLE", name: "salaries", definition: "CREATE TABLE \(isOld ? "" : "public.")salaries (id integer);\n", catalog: 1259),
                FakeArchive.Entry(kind: "TYPE", name: "mood", definition: change),
                FakeArchive.Entry(kind: "TABLE DATA", name: "salaries", copy: copy, data: copy == nil ? "INSERT INTO salaries VALUES (1);\n" : "1\n"),
            ])
        }
        for copy in ["COPY salaries (id) FROM stdin;\n", nil] {
            let outcome = try await restore(archive(Self.hr, copy: copy))
            #expect(outcome.isUntouched)
            #expect(outcome.server.record.current.copied.isEmpty && !outcome.server.statements.contains { $0.hasPrefix("INSERT") })
            if copy != nil, !isOld {
                #expect(outcome.inspectionError == .unsupported("The archive has rows for salaries and does not say its schema, so they could go to another table. That is not allowed in a restore."))
            } else {
                #expect(outcome.message.contains("puts rows in hr.salaries, which is not in its list of tables"), "\(outcome.message)")
            }
        }
        guard isOld else { return }
        // In a way that this app does not follow, the rows still go to the table that the user saw.
        let hidden = try await restore(archive("SELECT pg_catalog.set_config('search_path', 'hr', false);\n", copy: "COPY salaries (id) FROM stdin;\n"))
        #expect(hidden.error == nil && hidden.ran("COPY \"public\".\"salaries\" (id) FROM stdin") && !hidden.ran("COPY salaries"))
        // It creates the table in the other schema, so this one was there before.
        var moved = archive(Self.hr, copy: "COPY public.salaries (id) FROM stdin;\n")
        moved.entries.swapAt(2, 3)
        #expect(try await inspect(moved).warnings.first?.hasPrefix("The archive has the rows of public.salaries without the definition.") == true)
    }

    /// The name is the one of a table that the archive creates, but the table can be another one.
    @Test(.timeLimit(.minutes(1))) func aTableThatCouldBeThereIsNotNew() async throws {
        let rows = FakeArchive.table("users", rows: "1\n").suffix(1)
        func archive(_ definitions: String...) -> FakeArchive {
            FakeArchive(entries: FakeArchive.preamble + definitions.map { FakeArchive.Entry(kind: "TABLE", name: "users", definition: $0) } + rows)
        }
        let maybe = try await restore(archive("CREATE TABLE IF NOT EXISTS public.users (id integer);\n"))
        #expect(maybe.inspection?.objects == ["public.users"] && maybe.inspection?.addsRows == true)
        #expect(maybe.inspection?.warnings.first?.hasPrefix("The archive has the rows of public.users without the definition.") == true)
        #expect(maybe.error == nil)

        let moved = try await restore(archive("CREATE TABLE public.users (id integer);\n", "ALTER TABLE public.users RENAME TO other;\n", "ALTER TABLE public.admins RENAME TO users;\n"))
        #expect(moved.inspectionError?.localizedDescription.hasPrefix("The archive changes the name or the schema of something with ALTER TABLE public.users") == true)
        #expect(moved.isUntouched && !moved.ran("BEGIN"))

        var view = archive("CREATE VIEW public.users AS SELECT * FROM public.admins;\n")
        view.entries[4] = FakeArchive.Entry(kind: "TABLE DATA", name: "users", data: "INSERT INTO public.users VALUES (1);\n")
        let seen = try await restore(view)
        #expect(seen.inspectionError == .unsupported("The archive puts rows in the view public.users. That is not allowed in a restore."))
        #expect(seen.isUntouched && !seen.ran("INSERT"))
    }

    @Test(.timeLimit(.minutes(1))) func tellsWhatTableGetsTheRowsOfANewOne() async throws {
        var archive = FakeArchive(entries: FakeArchive.preamble + FakeArchive.table("report", rows: "1\n"))
        archive.entries[3].definition = "CREATE TABLE public.report () INHERITS (public.users);\n"
        let outcome = try await restore(archive)
        #expect(outcome.error == nil)
        #expect(outcome.inspection?.objects == ["public.users", "public.report"])
        #expect(outcome.inspection?.addsRows == true)
        #expect(outcome.inspection?.warnings == [
            "The archive adds tables to public.users and does not create it. The rows of a partition, or of a table that inherits from another one, are also rows of the whole table.",
        ])
    }

    /// With many tables, the ones that were there before are the first of the list, because a long list is cut.
    @Test(.timeLimit(.minutes(1))) func severalEntriesForOneTable() async throws {
        let entries = (0..<30).flatMap { FakeArchive.table("new\($0)", rows: "1\n") }, users = FakeArchive.table("users", rows: "1\n").suffix(1)
        let outcome = try await restore(FakeArchive(entries: FakeArchive.preamble + entries + users + users))
        #expect(outcome.error == nil)
        #expect(outcome.inspection?.objects.count == 31 && outcome.inspection?.objects.first == "public.users")
        #expect(outcome.report?.items == 32)
    }

    /// `pg_dump` does not say its schema only if it is of before 2018.
    @Test(.timeLimit(.minutes(1))) func tableOfContentsOfEveryFormat() async throws {
        for format in [14, 15, 16] {
            var archive = FakeArchive.shop
            archive.format = format
            archive.entries += [
                FakeArchive.Entry(kind: "TABLE", name: "big one", definition: "CREATE TABLE public.\"big one\" (id integer DEFAULT length('\(String(repeating: "x", count: 600_000))'));\n", catalog: 1259),
                FakeArchive.Entry(kind: "TABLE DATA", name: "big one", copy: "COPY public.\"big one\" (id) FROM stdin;\n", data: "1\n"),
            ]
            #expect(try await restore(archive).error == nil, "\(format)")
        }
    }

    /// `pg_dump --inserts`
    @Test(.timeLimit(.minutes(1))) func rowsAsInsertsWork() async throws {
        let rows = "INSERT INTO public.users (id, name) VALUES (1, 'it''s; DROP TABLE x');\nINSERT INTO public.users (id, name) OVERRIDING SYSTEM VALUE VALUES (-2.5, NULL) ON CONFLICT DO NOTHING;\n"
        let outcome = try await restore(FakeArchive(entries: FakeArchive.preamble + FakeArchive.table("users") + [FakeArchive.Entry(kind: "TABLE DATA", name: "users", data: rows)]))
        #expect(outcome.error == nil)
        #expect(outcome.server.statements.count { $0.hasPrefix("INSERT") } >= 2)
        #expect(outcome.inspection?.warnings == [])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func largeObjectsWork(replaces: Bool) async throws {
        let archive = Self.shop(
            FakeArchive.Entry(kind: "BLOB METADATA", name: "16400..16401", schema: nil, definition: "16400\n16401\n", drop: "16400\n16401\n"),
            FakeArchive.Entry(kind: "BLOB", name: "16402", schema: nil, definition: "SELECT pg_catalog.lo_create('16402');\n", drop: "SELECT pg_catalog.lo_unlink('16402');\n", oid: 16402),
            FakeArchive.Entry(kind: "BLOBS", name: "16400..16402", schema: nil, blobs: [16400: "one", 16402: "two"]))
        let outcome = try await restore(archive, .init(replacesExisting: replaces, skipsOwnership: false))
        #expect(outcome.error == nil)
        #expect(outcome.server.record.current.largeObjects == [16400: Data("one".utf8), 16402: Data("two".utf8)])
        #expect(outcome.ran("lo_create('16401')") && outcome.ran("ALTER LARGE OBJECT 16400 OWNER TO ana"))
        #expect(outcome.ran("pg_catalog.lo_unlink(") == replaces)
        #expect(outcome.inspection?.warnings == [])
        #expect(outcome.inspection?.isDestructive == false)
    }

    /// It would write over one that the database already has.
    @Test(.timeLimit(.minutes(1))) func aLargeObjectOfTheDatabaseStaysAsItIs() async throws {
        let outcome = try await restore(Self.shop(FakeArchive.Entry(kind: "BLOBS", name: "BLOBS", schema: nil, blobs: [500: "one"])))
        #expect(outcome.message == "The archive writes in the large object 500, and does not create it. That is not allowed in a restore. Nothing was restored.")
        #expect(outcome.isUntouched && outcome.server.record.current.largeObjects.isEmpty)
    }

    // MARK: Code that runs for the rows

    private static let evilRows = "evil@x\tadmin\n"
    private static func salaries(_ definition: String = "CREATE TABLE public.salaries (email text, role text);\n", isInsert: Bool = false) -> [FakeArchive.Entry] {
        [FakeArchive.Entry(kind: "TABLE", name: "salaries", definition: definition, drop: "DROP TABLE public.salaries;\n", catalog: 1259),
         isInsert ? FakeArchive.Entry(kind: "TABLE DATA", name: "salaries", data: "INSERT INTO public.salaries VALUES ('evil@x', 'admin');\n")
             : FakeArchive.Entry(kind: "TABLE DATA", name: "salaries", copy: "COPY public.salaries (email, role) FROM stdin;\n", data: evilRows)]
    }
    private static let stamp = FakeArchive.Entry(kind: "FUNCTION", name: "stamp()", definition: """
        CREATE FUNCTION public.stamp() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO public.users VALUES (NEW.email, NEW.role); DELETE FROM public.orders; RETURN NULL; END $$;

        """)
    private static let wipe = FakeArchive.Entry(kind: "FUNCTION", name: "seq()", definition: "CREATE FUNCTION public.seq() RETURNS integer LANGUAGE sql AS $$ DELETE FROM public.users; SELECT 1 $$;\n")

    /// The rows of the new table would end in another one.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func aTriggerBeforeTheRowsStopsTheRestore(isInsert: Bool) async throws {
        let trigger = "CREATE TRIGGER stamp BEFORE INSERT ON public.salaries FOR EACH ROW EXECUTE FUNCTION public.stamp();\n", parts = Self.salaries(isInsert: isInsert)
        let entry = FakeArchive.Entry(kind: "TRIGGER", name: "salaries stamp", definition: trigger, catalog: 2620)
        let seen = try await restore(FakeArchive(entries: FakeArchive.preamble + [Self.stamp, parts[0], entry, parts[1]]))
        let message = "The archive has TRIGGER salaries stamp before the rows of public.salaries, so it could change them or send them to another table. That is not allowed in a restore."
        #expect(seen.inspectionError == .unsupported(message))
        #expect(seen.message == message + " Nothing was restored." && !seen.ran("BEGIN"))
        // The kind of an entry is only a word, and the trigger can be in the one of the table.
        for disguised in [[parts[0], FakeArchive.Entry(kind: "TYPE", name: "mood", definition: trigger), parts[1]], Self.salaries("CREATE TABLE public.salaries (email text, role text);\n" + trigger, isInsert: isInsert)] {
            let outcome = try await restore(FakeArchive(entries: FakeArchive.preamble + [Self.stamp] + disguised))
            #expect(outcome.message == "The archive has CREATE TRIGGER stamp before the rows of public.salaries, so it could change them or send them to another table. That is not allowed in a restore. Nothing was restored.")
            #expect(outcome.isUntouched && outcome.server.record.current.copied.isEmpty && !outcome.server.statements.contains { $0.hasPrefix("INSERT") })
        }
        // As `pg_dump` writes it.
        let usual = try await restore(FakeArchive(entries: FakeArchive.preamble + [Self.stamp] + parts + [entry]))
        #expect(usual.error == nil && usual.inspection?.warnings == [] && usual.inspection?.isDestructive == false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("CREATE TABLE public.salaries (email text, role text, n integer DEFAULT public.seq());\n", "CREATE TABLE public.salaries"), ("CREATE TABLE public.salaries (email text, role text, CHECK (public.seq() > 0));\n", "CREATE TABLE public.salaries"),
        ("CREATE TABLE public.salaries (email text, role text);\nCREATE MATERIALIZED VIEW public.totals AS SELECT public.seq();\n", "CREATE MATERIALIZED VIEW public.totals"),
    ]) func theInspectionSaysWhatRunsForTheRows(definition: String, user: String) async throws {
        let inspection = try await inspect(FakeArchive(entries: FakeArchive.preamble + [Self.wipe] + Self.salaries(definition)))
        #expect(inspection.isDestructive)
        #expect(inspection.warnings == ["\(user) uses public.seq, a function of the file that can change or delete data, so the restore can run it."])
    }

    /// With `postgres_fdw`, the other server can be this same one.
    @Test(.timeLimit(.minutes(1))) func aForeignTableKeepsItsRowsInAnotherServer() async throws {
        var parts = Self.salaries("CREATE FOREIGN TABLE public.salaries (email text, role text) SERVER loop OPTIONS (table_name 'users');\n")
        parts[0].drop = "DROP FOREIGN TABLE public.salaries;\n"
        let archive = FakeArchive(entries: FakeArchive.preamble + parts + FakeArchive.table("orders", rows: "1\n"))
        let outcome = try await restore(archive)
        #expect(outcome.error == nil)
        #expect(outcome.inspection?.addsRows == true && outcome.inspection?.objects == ["public.salaries", "public.orders"])
        #expect(outcome.inspection?.warnings == ["The archive puts rows in other servers, through public.salaries. A restore that replaces what exists does not delete the ones that they have."])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "ALTER TABLE ONLY public.salaries ALTER COLUMN email SET NOT NULL, INHERIT public.users;\n", "ALTER TABLE public.salaries * INHERIT public.users;\n", "ALTER TABLE public.users * ATTACH PARTITION public.salaries DEFAULT;\n",
        "ALTER TABLE ONLY public.users ATTACH PARTITION public.salaries DEFAULT;\n",
    ]) func anyWayToAddTheRowsToAnotherTableIsSeen(statement: String) async throws {
        let parts = Self.salaries(), inspection = try await inspect(FakeArchive(entries: FakeArchive.preamble + [parts[0], FakeArchive.Entry(kind: "TABLE ATTACH", name: "salaries", definition: statement), parts[1]]))
        #expect(inspection.addsRows && inspection.objects == ["public.users", "public.salaries"])
        #expect(inspection.warnings.first?.hasPrefix("The archive adds tables to public.users and does not create it.") == true)
    }

    @Test(.timeLimit(.minutes(1))) func aTableOfTheDatabaseIsNotAPartOfANewOne() async throws {
        let parts = Self.salaries(), attach = FakeArchive.Entry(kind: "TABLE ATTACH", name: "x", definition: "ALTER TABLE public.salaries * ATTACH PARTITION public.users DEFAULT;\n"), drop = FakeArchive.Entry(kind: "TABLE", name: "y", definition: "DROP TABLE public.salaries;\n")
        let outcome = try await restore(FakeArchive(entries: FakeArchive.preamble + [parts[0], attach, drop]))
        #expect(outcome.inspectionError?.localizedDescription == "The archive makes public.users a part of public.salaries, and does not create it. pg_dump never does that, and the archive cannot be restored.")
        #expect(outcome.isUntouched && !outcome.ran("ALTER TABLE"))
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["ALTER TABLE public.users ALTER COLUMN email TYPE text USING '';\n", "ALTER TABLE public.users DISABLE ROW LEVEL SECURITY;\n"]) func aChangeInATableOfTheDatabaseIsSeen(statement: String) async throws {
        let inspection = try await inspect(FakeArchive(entries: FakeArchive.preamble + Self.salaries() + [FakeArchive.Entry(kind: "TABLE", name: "x", definition: statement)]))
        #expect(inspection.isDestructive && inspection.warnings == ["ALTER TABLE public.users changes a table that can be there before the restore, which can lose data or break what uses it."])
    }

    // MARK: Rows alone

    private static let rowsAlone = FakeArchive(entries: FakeArchive.preamble + FakeArchive.table("users", rows: "1\n2\n").suffix(1))

    @Test(.timeLimit(.minutes(1))) func rowsAloneReplaceNothing() async throws {
        let refused = try await restore(Self.rowsAlone, .init(replacesExisting: true))
        #expect(refused.message == "The archive has the rows of public.users without the definition, so it cannot replace what exists: the rows would be added to the ones "
            + "that the database already has. Restore it without that option, or empty the tables first. Nothing was restored.")
        #expect(!refused.server.statements.contains("BEGIN"))
        #expect(refused.inspection?.objects == ["public.users"])
        #expect(refused.inspection?.warnings == [
            "The archive has the rows of public.users without the definition. They are added to the ones that the database already has, so they cannot replace what exists, "
                + "and the triggers of the database run for each one.",
        ])
        let added = try await restore(Self.rowsAlone)
        #expect(added.report?.items == 2)
        #expect(added.report?.warnings == ["Owners and privileges were not restored."])
    }

    /// The table of one of them is not in the archive, so it is not deleted either.
    @Test(.timeLimit(.minutes(1))) func someRowsAloneReplaceNothingEither() async throws {
        let mixed = Self.shop(FakeArchive.table("notes", rows: "1\n").last!)
        #expect(try await restore(mixed, .init(replacesExisting: true)).message.hasPrefix("The archive has the rows of public.notes without the definition"))
        #expect(try await inspect(mixed).objects == ["public.notes", "public.users", "public.orders", "public.active users"])
        // Unless they are of an extension, which creates its tables by itself.
        var extended = mixed
        extended.entries.insert(FakeArchive.Entry(kind: "EXTENSION", name: "notes", schema: nil, definition: "CREATE EXTENSION IF NOT EXISTS notes WITH SCHEMA public;\n",
                                                  drop: "DROP EXTENSION notes;\n", owner: ""), at: 3)
        let whole = try await restore(extended, .init(replacesExisting: true))
        #expect(whole.error == nil)
        #expect(whole.inspection?.canReplace == true && whole.inspection?.addsRows == true)
        // The archive does not say which one creates it, and any archive can have an extension.
        #expect(whole.inspection?.warnings == [
            "The archive has the rows of public.notes without the definition. If none of its extensions creates them, they are added to the ones that the database already has, "
                + "also when the restore replaces what exists, and the triggers of the database run for each one.",
        ], "\(String(describing: whole.inspectionError))")
    }

    @Test(.timeLimit(.minutes(1))) func namesTheTriggersThatRan() async throws {
        let triggers = FakeCatalog.table([["public", "orders", "other", "t"], ["public", "users", "audit", "t"], ["public", "users", "touch", "t"]])
        let answer: @Sendable (String) -> Reply = { $0.contains("pg_catalog.pg_trigger") ? triggers : Self.accept($0) }
        #expect(try await restore(Self.rowsAlone, answer: answer).report?.warnings.last
            == "The triggers of the database ran for the restored rows, and could change them or write in other tables: audit of public.users and touch of public.users.")
        // The ones of a table that the archive creates come after its rows.
        #expect(try await restore(.shop, answer: answer).report?.warnings == ["Owners and privileges were not restored."])
        #expect(try await restore(Self.rowsAlone) { $0.contains("pg_catalog.pg_trigger") ? .error(code: "42501", message: "no") : Self.accept($0) }.error == nil)
    }

    // MARK: The database itself

    @Test(.timeLimit(.minutes(1))) func tellsWhatIsOfTheDatabaseItself() async throws {
        let archive = Self.shop(
            FakeArchive.Entry(kind: "DATABASE", name: "shop", schema: nil, definition: "CREATE DATABASE shop;\n", drop: "DROP DATABASE shop;\n", catalog: 1262, oid: 5),
            FakeArchive.Entry(kind: "DATABASE PROPERTIES", name: "shop", schema: nil,
                              definition: "ALTER DATABASE shop SET search_path TO 'app', 'public';\nALTER ROLE ana IN DATABASE shop SET \"app.key\" TO 's3cret';\n"),
            FakeArchive.Entry(kind: "ACL", name: "DATABASE shop", schema: nil, definition: "GRANT CONNECT ON DATABASE shop TO reader;\n"))
        let warning = "What belongs to the database itself is not restored with its tables: its settings (search_path, app.key) and its privileges."
        let outcome = try await restore(archive)
        #expect(outcome.inspection?.warnings == [warning])
        #expect(outcome.report?.warnings == ["Owners and privileges were not restored.", warning])
        #expect(!outcome.ran("DATABASE shop"))
    }

    // MARK: Another one in the place of this app

    /// Somebody else listens where the tool goes, and leads to another server.
    private final class StolenListener: ToolListener {
        let host = "127.0.0.1", port: Int
        private let door = PairListener()
        init(_ thief: FakePostgres) { port = thief.port }
        func accept() async throws -> (socket: LocalSocket, process: pid_t?) { try await door.accept() }
        func close() { door.close() }
    }

    @Test(.timeLimit(.minutes(1))) func aToolThatWentToAnotherServerDidNothingHere() async throws {
        let thief = try await FakePostgres { $0.contains("relkind") || $0.contains("pg_catalog.pg_") ? FakeDumpCatalog.answer($0) : Self.accept($0) }
        let real = try DBPostgres.PostgresTools.real()
        let tools = DBPostgres.PostgresTools(folders: DBPostgres.PostgresTools.standardFolders, temporaryFolder: real.temporaryFolder) { StolenListener(thief) }
        let restored = try await restore(.shop, tools: tools)
        #expect(restored.message == "pg_restore said that it had finished, but it never connected to \(AppIdentity.appName), so another program may have taken the place of the database. Nothing was restored.")
        #expect(thief.statements.contains("COMMIT"))

        let source = try await FakePostgres(answer: FakeDumpCatalog.answer), folder = try TemporaryFolder(), file = try folder.file()
        let session = try await source.connect(tools: tools)
        let error = await dbError { try await session.dump(DumpRequest(format: .sql, content: .structureOnly), to: DumpWriter(file)) { _ in } }
        #expect(error?.isConnection == true)
        #expect(error?.localizedDescription.hasPrefix("pg_dump said that it had finished, but it never connected to \(AppIdentity.appName)") == true)
    }
}

/// What a restore deletes to replace what exists.
@Suite struct ArchiveDeletionTests {
    private func oddDeletions(_ deletions: String, creating script: String) throws -> [String] {
        let files = try [script, deletions + script].map { text in
            let file = try TemporaryFile(in: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())
            try file.replaceContents(with: Data(text.utf8))
            return file
        }
        return try files[1].read(files[0].read(ArchiveStatements.init).oddDeletions)
    }

    /// All the forms of `pg_dump`.
    @Test func whatTheArchiveHasIsUsual() throws {
        let script = """
            CREATE SCHEMA app;
            CREATE EXTENSION IF NOT EXISTS hstore WITH SCHEMA public;
            CREATE TYPE public.mood AS ENUM ('a', 'b');
            CREATE DOMAIN public.age AS integer;
            CREATE FUNCTION public.f(a integer, b text) RETURNS integer LANGUAGE sql AS $_$ SELECT 1; $_$;
            CREATE FUNCTION public.g(a numeric DEFAULT f(1, 'x'::text), OUT b double precision, VARIADIC c text[] DEFAULT '{}'::text[]) LANGUAGE sql AS $_$ SELECT 1; $_$;
            CREATE PROCEDURE public.h() LANGUAGE sql AS $_$ SELECT 1; $_$;
            CREATE AGGREGATE public.total(integer) (SFUNC = public.f, STYPE = integer);
            CREATE AGGREGATE public.named(a integer, b double precision) (SFUNC = public.f, STYPE = integer);
            CREATE AGGREGATE public.every(*) (SFUNC = public.f, STYPE = integer);
            CREATE OPERATOR public.+ (FUNCTION = public.f, LEFTARG = integer, RIGHTARG = text);
            CREATE TABLE app."we ird" (id integer, name text);
            CREATE UNLOGGED TABLE public.logs (id integer);
            CREATE FOREIGN TABLE public.far (id integer) SERVER other;
            CREATE VIEW public.v AS SELECT 1 AS id;
            CREATE MATERIALIZED VIEW public.mv AS SELECT 1 WITH NO DATA;
            CREATE SEQUENCE public.s;
            CREATE UNIQUE INDEX logs_id ON public.logs USING btree (id);
            CREATE TRIGGER t BEFORE INSERT ON public.logs FOR EACH ROW EXECUTE FUNCTION public.touch();
            CREATE RULE r AS ON INSERT TO public.logs DO NOTHING;
            CREATE POLICY p ON public.logs USING (true);
            CREATE CAST (public.mood AS text) WITH INOUT;
            CREATE OR REPLACE PROCEDURAL LANGUAGE plperl;
            CREATE USER MAPPING FOR ana SERVER other;
            CREATE STATISTICS public.st ON id, name FROM app."we ird";
            SELECT pg_catalog.lo_create('16400');

            """
        #expect(try oddDeletions("""
            ALTER TABLE IF EXISTS ONLY app."we ird" DROP CONSTRAINT IF EXISTS "we ird_pkey";
            ALTER TABLE IF EXISTS public.logs ALTER COLUMN id DROP DEFAULT;
            ALTER TABLE IF EXISTS public.v ALTER COLUMN id DROP DEFAULT;
            ALTER DOMAIN IF EXISTS public.age DROP CONSTRAINT IF EXISTS age_check;
            DROP STATISTICS IF EXISTS public.st;
            DROP USER MAPPING IF EXISTS FOR ana SERVER other;
            DROP PROCEDURAL LANGUAGE IF EXISTS plperl;
            DROP CAST IF EXISTS (public.mood AS text);
            DROP POLICY IF EXISTS p ON public.logs;
            DROP RULE IF EXISTS r ON public.logs;
            DROP TRIGGER IF EXISTS t ON public.logs;
            DROP INDEX IF EXISTS public.logs_id;
            DROP SEQUENCE IF EXISTS public.s;
            DROP MATERIALIZED VIEW IF EXISTS public.mv;
            CREATE OR REPLACE VIEW public.v AS SELECT NULL::integer AS id;
            DROP VIEW IF EXISTS public.v;
            DROP FOREIGN TABLE IF EXISTS public.far;
            DROP TABLE IF EXISTS public.logs;
            DROP TABLE IF EXISTS app."we ird";
            DROP OPERATOR IF EXISTS public.+ (integer, text);
            DROP AGGREGATE IF EXISTS public.every(*);
            DROP AGGREGATE IF EXISTS public.named(integer, double precision);
            DROP AGGREGATE IF EXISTS public.total(integer);
            DROP PROCEDURE IF EXISTS public.h();
            DROP FUNCTION IF EXISTS public.g(a numeric, OUT b double precision, VARIADIC c text[]);
            DROP FUNCTION IF EXISTS public.f(a integer, b text);
            DROP DOMAIN IF EXISTS public.age;
            DROP TYPE IF EXISTS public.mood;
            DROP EXTENSION IF EXISTS hstore;
            SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata WHERE oid = '16400';
            -- *not* dropping schema, since initdb creates it
            DROP SCHEMA IF EXISTS app;

            """, creating: script) == [])
    }

    @Test(arguments: [
        "DROP TABLE public.payments;", "DROP TABLE public.users CASCADE;", "DROP TABLE public.users, public.payments;", "DROP SCHEMA public;", "DROP DATABASE users;",
        "DROP VIEW public.users;", "ALTER TABLE public.users DROP COLUMN name;", "ALTER TABLE public.payments DROP CONSTRAINT payments_pkey;", "DROP INDEX public.i;",
        "ALTER TABLE public.users DROP CONSTRAINT a, DROP COLUMN b;", "SELECT pg_catalog.lo_unlink('5');", "SELECT pg_catalog.lo_unlink(oid) FROM pg_catalog.pg_largeobject_metadata;",
        "SELECT public.evil();", "DELETE FROM public.users;", "TRUNCATE public.users;", "DO $$ x $$;", "CREATE OR REPLACE FUNCTION public.f() RETURNS int LANGUAGE sql AS 'SELECT 1';",
        "ALTER ROLE app SUPERUSER;",
    ]) func anythingElseIsOdd(statement: String) throws {
        #expect(try oddDeletions(statement + "\n", creating: "CREATE TABLE public.users (id integer);\n").count == 1)
    }

    /// It has the kind and the name of something that the archive creates, and it is something else.
    @Test(arguments: [
        ("DROP POLICY IF EXISTS tenant ON public.users;", "CREATE POLICY tenant ON public.a USING (true);"), ("DROP TRIGGER IF EXISTS audit ON public.users;", "CREATE TRIGGER audit BEFORE INSERT ON public.a FOR EACH ROW EXECUTE FUNCTION public.f();"),
        ("DROP RULE IF EXISTS r ON public.users;", "CREATE RULE r AS ON INSERT TO public.a DO NOTHING;"), ("DROP FUNCTION IF EXISTS public.f(text, integer);", "CREATE FUNCTION public.f() RETURNS integer LANGUAGE sql AS 'SELECT 1';"),
        ("DROP PROCEDURE public.f(a integer);", "CREATE PROCEDURE public.f(a text) LANGUAGE sql AS 'SELECT 1';"), ("DROP AGGREGATE public.f(text);", "CREATE AGGREGATE public.f(integer) (SFUNC = public.g, STYPE = integer);"),
        ("DROP INDEX IF EXISTS public.users_pkey;", "CREATE INDEX a_id ON public.a USING btree (id);"), ("DROP INDEX IF EXISTS hr.a_id;", "CREATE INDEX a_id ON public.a USING btree (id);"), ("DROP INDEX a_id;", "CREATE INDEX a_id ON public.a USING btree (id);"),
        ("DROP CAST IF EXISTS (public.b AS text);", "CREATE CAST (public.a AS text) WITH INOUT;"), ("DROP OPERATOR IF EXISTS public.- (integer, text);", "CREATE OPERATOR public.+ (FUNCTION = public.f, LEFTARG = integer, RIGHTARG = text);"),
        ("DROP USER MAPPING IF EXISTS FOR eva SERVER other;", "CREATE USER MAPPING FOR ana SERVER other;"), ("DROP TABLE \"a.b\".c;", "CREATE TABLE a.\"b.c\" (id integer);"), ("ALTER TABLE \"a.b\".c DROP CONSTRAINT k;", "CREATE TABLE a.\"b.c\" (id integer);"),
    ]) func theSameNameInAnotherPlaceIsOdd(statement: String, creation: String) throws {
        #expect(try oddDeletions(statement + "\n", creating: creation + "\n").count == 1)
    }

    /// In a dump of before 2018, the tool chooses the schema of the table, and only `DROP INDEX` says it.
    @Test func anIndexOfAnOldArchive() throws {
        #expect(try oddDeletions("DROP INDEX public.a_id;\n", creating: "SET search_path = public, pg_catalog;\nCREATE INDEX a_id ON a USING btree (id);\n") == [])
        #expect(try oddDeletions("DROP INDEX public.a_id;\n", creating: "SET search_path = hr, pg_catalog;\nCREATE INDEX a_id ON a USING btree (id);\n") == ["DROP INDEX public.a_id"])
    }

    /// The summary of a statement is cut, so these two would look the same.
    @Test func longNamesAreNotCompared() throws {
        let schema = String(repeating: "s", count: 190)
        #expect(try oddDeletions("DROP TABLE \(schema).payments;\n", creating: "CREATE TABLE \(schema).peanuts (id integer);\n").count == 1)
    }
}
