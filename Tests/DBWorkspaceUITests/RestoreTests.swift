import DBCore
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// Restores from a window (DMP-6 to DMP-9, DMP-12).
@MainActor
struct RestoreTests {
    private let tables = [FakeTable.users(), .users(3, name: "orders"), .view()]

    private func entries(of fixture: Fixture, count: Int = 1, where condition: (HistoryEntry) -> Bool = { $0.status != .running }) async throws -> [HistoryEntry] {
        for _ in 0..<500 {
            let found = try await fixture.entries.filter(condition)
            if found.count >= count { return found }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Failure("There is no entry in the history.")
    }

    // MARK: The copy

    @Test func whatTheUserSawIsWhatIsRestored() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let draft = try await fixture.openDump()
        guard case .ready(let inspection, let copy) = draft.phase else { return #expect(Bool(false), "It was not read") }
        #expect(inspection.objects == ["public.orders", "public.users"] && copy.size == 17)
        try Data("DROP DATABASE shop".utf8).write(to: draft.url)
        let transfer = try fixture.confirm(draft)
        #expect(fixture.workspace.transfers.sheet == nil)
        try await transfer.settled()
        let restored = try #require(fixture.dumps.restored.first)
        #expect(restored.contents == "what the user saw")
        #expect(restored.options == RestoreOptions(replacesExisting: false, skipsOwnership: true) && restored.config.database == "shop")
        #expect(transfer.title == "Restored shop.dump into “shop”" && transfer.tone == .success)
    }

    @Test func theCopyGoesAwayAtTheEnd() async throws {
        let fixture = try Fixture(FakeServer(tables))
        _ = try await fixture.openDump()
        #expect(fixture.copies.alive == 1)
        fixture.workspace.transfers.closeSheet()
        try await until { fixture.copies.alive == 0 }
        let gate = fixture.dumps.hold(.restore)
        func start() async throws -> Transfer { try fixture.confirm(try await fixture.openDump()) }
        let transfer = try await start()
        try await until { !fixture.dumps.restored.isEmpty }
        #expect(fixture.copies.alive == 1)
        gate.open()
        try await transfer.settled()
        try await until { fixture.copies.alive == 0 }
    }

    @Test func aFileThatIsNotADumpSaysWhy() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.failures, [.inspect: .file("The file is not a dump that the app can read.")])
        let draft = try await fixture.openDump("PK")
        #expect(draft.problem == Failure("The file is not a dump that the app can read."))
        draft.confirm()
        #expect(!draft.canConfirm && fixture.workspace.transfers.all.isEmpty)
        fixture.workspace.transfers.closeSheet()

        let missing = try await fixture.openDump(at: fixture.folder.url.appending(path: "nothing.dump"))
        #expect(missing.problem?.message.hasPrefix("The file could not be opened") == true)
        fixture.workspace.transfers.closeSheet()
        // A pipe that nobody writes would never end.
        let pipe = fixture.folder.url.appending(path: "pipe.dump")
        #expect(mkfifo(pipe.path(percentEncoded: false), 0o600) == 0)
        #expect(try await fixture.openDump(at: pipe).problem == Failure("It is not a regular file."))
        fixture.workspace.transfers.closeSheet()
        #expect(try await fixture.openDump(at: fixture.folder.url).problem != nil)
    }

    @Test func aDumpOfAnotherServerIsRefused() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql))
        #expect(try await fixture.openDump().problem == Failure("It is a dump of MySQL, and this connection is PostgreSQL."))
        fixture.workspace.transfers.closeSheet()
        fixture.dumps.set(\.inspection, DumpInspection(format: .redisKeys))
        #expect(try await fixture.openDump().problem == Failure("It is a dump of Redis, and this connection is PostgreSQL."))
        fixture.workspace.transfers.closeSheet()
        // An SQL file does not have to say it.
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql))
        #expect(try await fixture.openDump().canConfirm)
    }

    @Test(arguments: [true, false]) func readingCanBeCancelled(whileCopying: Bool) async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        _ = whileCopying ? fixture.copies.hold() : fixture.dumps.hold(.inspect)
        let url = fixture.folder.url.appending(path: "shop.dump")
        try Data("x".utf8).write(to: url)
        fixture.files.url = url
        fixture.workspace.perform(.restore)
        try await until { fixture.workspace.transfers.sheet != nil }
        fixture.workspace.transfers.closeSheet()
        try await until { fixture.copies.alive == 0 }
        await settle()
        #expect(fixture.workspace.transfers.sheet == nil && fixture.workspace.transfers.all.isEmpty)
        #expect(fixture.workspace.canPerform(.restore))
    }

    @Test func cancellingThePanelDoesNothing() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        fixture.workspace.perform(.restore)
        #expect(!fixture.workspace.canPerform(.restore))
        try await until { fixture.workspace.canPerform(.restore) }
        #expect(fixture.files.questions == 1 && fixture.workspace.transfers.sheet == nil && fixture.workspace.failure == nil)
    }

    /// Another sheet would take the place of the one of the file, which would be dropped without a word.
    @Test func nothingElseOpensWhileAFileIsChosen() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = Gate(), url = fixture.folder.url.appending(path: "old.dump")
        let earlier = try await fixture.dump()
        try await earlier.settled()
        try Data("what the user saw".utf8).write(to: url)
        (fixture.files.url, fixture.files.gate) = (url, gate)
        fixture.workspace.perform(.restore)
        try await until { fixture.files.questions == 1 }
        #expect(!fixture.workspace.canPerform(.dump) && !fixture.workspace.canPerform(.newQuery))
        fixture.workspace.perform(.dump)
        fixture.workspace.transfers.prepareDump(database: "shop")
        fixture.workspace.transfers.show(earlier)
        #expect(fixture.workspace.transfers.sheet == nil)
        gate.open()
        try await until { fixture.workspace.transfers.sheet != nil }
        guard case .restore(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "It is another sheet") }
        #expect(draft.url == url)
    }

    @Test func aWindowThatClosedReadsNothing() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = Gate()
        try await fixture.start()
        fixture.files.url = fixture.folder.url.appending(path: "shop.dump")
        fixture.files.gate = gate
        fixture.workspace.perform(.restore)
        try await until { fixture.files.questions == 1 }
        fixture.workspace.close()
        gate.open()
        try await until { !fixture.workspace.transfers.isChoosingFile }
        #expect(fixture.workspace.transfers.sheet == nil)
    }

    // MARK: Before it runs

    @Test func readOnlyStopsIt() async throws {
        let fixture = try Fixture(FakeServer(tables), safeMode: .readOnly)
        try await fixture.start()
        fixture.workspace.perform(.restore)
        #expect(fixture.workspace.failure?.message == "This connection is read-only" && fixture.files.questions == 0)

        // Also when it changes with the sheet open.
        var connection = fixture.workspace.connection
        connection.safeMode = .off
        fixture.workspace.update(connection)
        fixture.workspace.failure = nil
        let draft = try await fixture.openDump()
        #expect(draft.canConfirm && draft.gate == .allowed && !draft.needsCommandKey)
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        draft.confirm()
        #expect(!draft.canConfirm && draft.gate == .refused(["This connection is read-only."]) && fixture.workspace.transfers.all.isEmpty)
    }

    @Test func theSafeModeAsks() async throws {
        let fixture = try Fixture(FakeServer(tables), safeMode: .confirmWrites)
        let draft = try await fixture.openDump()
        #expect(draft.gate == .needsConfirmation(["This connection asks before every write."]) && draft.needsCommandKey && !draft.isDestructive)
        draft.options.replacesExisting = true
        #expect(draft.gate == .needsConfirmation(["This connection asks before every write.", "What “shop” has with the same names is deleted first."]) && draft.isDestructive)
        fixture.workspace.transfers.closeSheet()

        // What deletes data asks with any mode.
        let other = try Fixture(FakeServer(tables))
        other.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres, isDestructive: true))
        let destructive = try await other.openDump()
        #expect(destructive.gate == .needsConfirmation(["The file deletes or changes data that is already there."]) && destructive.needsCommandKey)
    }

    @Test func productionAsksForTheNameOfTheDatabase() async throws {
        let fixture = try Fixture(FakeServer(tables), environment: .production)
        let draft = try await fixture.openDump()
        #expect(draft.asksForName && draft.needsCommandKey)
        for wrong in ["", "Shop", "shop2"] {
            draft.typedName = wrong
            #expect(!draft.isNameWrong)
            draft.confirm()
            #expect(draft.isNameWrong && fixture.workspace.transfers.all.isEmpty)
        }
        draft.typedName = "shop"
        #expect(!draft.isNameWrong)
        try await fixture.confirm(draft).settled()
        #expect(fixture.dumps.restored.count == 1)
    }

    @Test func theOptionsArrive() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let draft = try await fixture.openDump()
        #expect(draft.hasOwnership)
        draft.options = RestoreOptions(replacesExisting: true, skipsOwnership: false)
        try await fixture.confirm(draft).settled()
        #expect(fixture.dumps.restored.first?.options == RestoreOptions(replacesExisting: true, skipsOwnership: false))
        #expect(try await entries(of: fixture).first?.statement == "Restore shop.dump into “shop”, replacing what exists")
    }

    @Test func theToolOnlyMattersWhereItIsUsed() async throws {
        let fixture = try Fixture(FakeServer(tables)), missing = "Install it with “brew install postgresql@17”."
        fixture.dumps.set(\.unavailable, [.postgresCustom: missing, .sql: missing])
        let draft = try await fixture.openDump()
        try await until { draft.toolProblem != nil }
        #expect(!draft.canConfirm)
        fixture.workspace.transfers.closeSheet()
        // The app runs these by itself (DMP-10).
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres))
        let script = try await fixture.openDump(name: "shop.sql")
        await settle()
        #expect(script.toolProblem == nil && script.canConfirm)
    }

    @Test func aRestoreDoesNotNeedTheToolOfADump() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.unavailable, [.postgresCustom: "pg_dump is not on this Mac."])
        fixture.dumps.set(\.canRestore, true)
        let draft = try await fixture.openDump()
        try await until { !draft.tools.isChecking }
        #expect(draft.toolProblem == nil && draft.canConfirm)
    }

    /// Without `pg_restore`, nobody can say what an archive has, and that is not a problem of the file.
    @Test func aFileThatNeedsAToolWaitsForIt() async throws {
        let fixture = try Fixture(FakeServer(tables)), missing = "pg_restore is not on this Mac. To install it, run “brew install postgresql@17” in Terminal."
        fixture.dumps.set(\.unavailable, [.postgresCustom: missing])
        fixture.dumps.set(\.failures, [.inspect: .unsupported(missing)])
        let draft = try await fixture.openDump("PGDMP what the user saw")
        guard case .needsTool = draft.phase else { return #expect(Bool(false), "It is \(draft.phase)") }
        #expect(draft.toolProblem == missing && draft.problem == nil && !draft.canConfirm)
        draft.confirm()
        #expect(fixture.workspace.transfers.all.isEmpty)
        // Still nothing.
        draft.checkTools()
        try await until { !draft.tools.isChecking }
        guard case .needsTool = draft.phase else { return #expect(Bool(false), "It is \(draft.phase)") }

        // The user installs it. The file is the one that was chosen, whatever happened to it meanwhile.
        try Data("something else".utf8).write(to: draft.url)
        fixture.dumps.set(\.unavailable, [:])
        fixture.dumps.set(\.failures, [:])
        draft.checkTools()
        try await until { draft.canConfirm }
        #expect(fixture.copies.alive == 1 && fixture.files.questions == 1)
        try await fixture.confirm(draft).settled()
        #expect(fixture.dumps.restored.first?.contents == "PGDMP what the user saw")
    }

    @Test func aToolIsOnlyBlamedForWhatItCouldRead() async throws {
        let missing = "pg_restore is not on this Mac.", fixture = try Fixture(FakeServer(tables))
        func problem(_ contents: String, _ failure: DBError, in fixture: Fixture) async throws -> String? {
            fixture.dumps.set(\.unavailable, [.postgresCustom: missing])
            fixture.dumps.set(\.failures, [.inspect: failure])
            defer { fixture.workspace.transfers.closeSheet() }
            return try await fixture.openDump(contents).problem?.message
        }
        #expect(try await problem("PGDMP", .file("The file is cut."), in: fixture) == "The file is cut.")
        #expect(try await problem("-- SQL", .unsupported("Line 3: \\! is a command."), in: fixture) == "Line 3: \\! is a command.")
        // Nobody should install something for a file that is for another server.
        let mysql = try Fixture(FakeServer(tables), engine: .mysql)
        #expect(try await problem("PGDMP", .unsupported(missing), in: mysql) == "It is a dump of PostgreSQL, and this connection is MySQL.")
        // The tool is there, and the reason is another one.
        fixture.dumps.set(\.unavailable, [:])
        fixture.dumps.set(\.failures, [.inspect: .unsupported("The archive cannot be restored.")])
        #expect(try await fixture.openDump("PGDMP").problem?.message == "The archive cannot be restored.")
    }

    /// `mysqldump` writes DROP TABLE before each table, so leaving the option off protects nothing.
    @Test func theHelpOfReplacingKnowsWhatTheFileDoesByItself() async throws {
        func help(_ engine: Engine, isDestructive: Bool, addsRows: Bool = false) async throws -> String {
            let fixture = try Fixture(FakeServer(tables), engine: engine)
            fixture.dumps.set(\.inspection, DumpInspection(format: DumpFormat.supported(by: engine)[0], engine: engine, isDestructive: isDestructive, addsRows: addsRows))
            return try await fixture.openDump().withoutReplacing
        }
        #expect(try await help(.mysql, isDestructive: true) == "Without it, only what the file itself drops or changes is replaced.")
        #expect(try await help(.mysql, isDestructive: false) == "Without it, the restore fails if a name is taken.")
        #expect(try await help(.postgres, isDestructive: false) == "Without it, the restore fails if a name is taken.")
        #expect(try await help(.mongodb, isDestructive: false) == "Without it, the documents are added to the collections that exist.")
        // The file of `mysqldump --no-create-info` does not fail: every row can be there twice.
        #expect(try await help(.mysql, isDestructive: false, addsRows: true) == "Without it, the rows are added to the ones that the tables already have.")
        #expect(try await help(.mysql, isDestructive: true, addsRows: true)
            == "Without it, only what the file itself drops or changes is replaced. Other rows are added to the ones that the tables already have.")
    }

    @Test func aFileWithOnlyRowsCannotReplace() async throws {
        func draft(_ inspection: DumpInspection, _ engine: Engine = .postgres) async throws -> RestoreDraft {
            let fixture = try Fixture(FakeServer(tables), engine: engine)
            fixture.dumps.set(\.inspection, inspection)
            return try await fixture.openDump()
        }
        let archive = try await draft(DumpInspection(format: .postgresCustom, engine: .postgres, objects: ["public.users"], canReplace: false, addsRows: true))
        #expect(!archive.canReplace && archive.canConfirm && archive.effectOnWhatExists == "The rows are added to the ones that the tables already have.")
        let script = try await draft(DumpInspection(format: .sql, engine: .postgres, isDestructive: true, addsRows: true))
        #expect(script.effectOnWhatExists == "It replaces only what the file itself drops or changes. Other rows are added to the ones that the tables already have.")
        #expect(try await draft(DumpInspection(format: .sql, engine: .postgres, isDestructive: true)).effectOnWhatExists == "It replaces only what the file itself drops or changes.")
        #expect(try await draft(DumpInspection(format: .sql, engine: .postgres, canReplace: false)).effectOnWhatExists == "The file drops nothing, so the restore fails if a name is taken.")
        #expect(try await !draft(DumpInspection(format: .sql, engine: .mysql, canReplace: false), .mysql).canReplace)
    }

    /// PostgreSQL runs it as it is, and refuses the option.
    @Test func anSQLFileReplacesOnlyWhatItDrops() async throws {
        let fixture = try Fixture(FakeServer(tables))
        #expect(try await fixture.openDump().canReplace)
        fixture.workspace.transfers.closeSheet()
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres))
        let draft = try await fixture.openDump(name: "shop.sql")
        #expect(!draft.canReplace && draft.canConfirm)

        let other = try Fixture(FakeServer(tables), engine: .mysql)
        other.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql))
        #expect(try await other.openDump(name: "shop.sql").canReplace)
    }

    // MARK: At the end

    /// The three that are one database have no name for it in their sessions.
    @Test(arguments: [nil, Services.file, Services.d1, .libSQL] as [ConnectionService?])
    func theWindowShowsWhatWasRestored(_ service: ConnectionService?) async throws {
        let fixture = if let service { try Fixture(FakeServer(tables), service) } else { try Fixture(FakeServer(tables)) }
        if service != nil { fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .sqlite, objects: ["users", "orders"])) }
        let users = try await fixture.open("users"), edited = try await fixture.open("orders")
        fixture.edit { edited.addRow() }
        let draft = try await fixture.openDump()
        let lists = fixture.server.calls(.listObjects)
        fixture.server.setRows([], of: "users")
        fixture.server.setRows([], of: "orders")
        fixture.server.state.withLock { $0.databases["shop"]?.append(.log()) }
        let transfer = try fixture.confirm(draft)
        try await transfer.settled()
        try await until { !users.isLoading && !fixture.workspace.catalog.objects.isLoading }
        #expect(fixture.server.calls(.listObjects) > lists && fixture.workspace.catalog.objects.value?.contains { $0.ref.name == "log" } == true)
        #expect(users.page?.result.rows.isEmpty == true)
        // The work of the user stays.
        #expect(edited.unsavedChangeCount == 1 && edited.page?.result.rows.count == 3)
        #expect(transfer.staleTabCount == 1 && transfer.staleNote?.hasPrefix("One open tab has changes") == true)
    }

    @Test func aWindowInAnotherDatabaseHasNothingToRefresh() async throws {
        let fixture = try Fixture(FakeServer(tables, others: ["analytics": []])), gate = fixture.dumps.hold(.restore)
        let transfer = try fixture.confirm(try await fixture.openDump())
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.link.database == "analytics" && !fixture.workspace.isChangingDatabase && !fixture.workspace.catalog.objects.isLoading }
        let lists = fixture.server.calls(.listObjects)
        gate.open()
        try await transfer.settled()
        await settle()
        #expect(fixture.server.calls(.listObjects) == lists && fixture.dumps.restored.first?.config.database == "shop")
    }

    @Test(arguments: [(Engine.postgres, "PostgreSQL undid the whole restore, so “shop” is as it was."),
                      (.mysql, "MySQL cannot undo a restore, so anything it changed before is still in “shop”. It had gone through 1 of 2 objects."),
                      (.mongodb, "MongoDB cannot undo a restore, so anything it changed before is still in “shop”. It had gone through 1 of 2 collections.")])
    func aFailureSaysWhatChanged(_ engine: Engine, _ expected: String) async throws {
        let fixture = try Fixture(FakeServer(tables), engine: engine)
        fixture.dumps.set(\.inspection, DumpInspection(format: DumpFormat.supported(by: engine)[0], engine: engine, objects: ["a", "b"]))
        fixture.dumps.set(\.progress, [DumpProgress(current: "a", completedObjects: 1, totalObjects: 2, bytes: 9, totalBytes: 17)])
        fixture.dumps.set(\.failures, [.restore: .server(ServerError(message: "duplicate key"))])
        let transfer = try fixture.confirm(try await fixture.openDump())
        try await transfer.settled()
        #expect(transfer.phase == .failed(Failure("duplicate key")) && transfer.title == "The restore into “shop” failed")
        #expect(transfer.aftermath == expected)
        #expect(transfer.results.map(\.label) == ["Duration"])
        let entry = try #require(try await entries(of: fixture).first)
        #expect(entry.status == .failed && entry.errorMessage == "duplicate key\n\(expected)")
    }

    @Test func aFileThatDoesNotFitInATransactionPromisesLess() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres, warnings: ["Line 3: VACUUM does not work inside a transaction. If the restore fails, part of it will stay."]))
        _ = fixture.dumps.hold(.restore)
        let transfer = try fixture.confirm(try await fixture.openDump())
        #expect(fixture.workspace.closingQuestion?.message == "A restore is still running and will be stopped. What it already did may stay in the database.")
        // Something can stay, so it asks as with the other servers.
        transfer.askToStop()
        #expect(transfer.isAskingToStop && transfer.phase == .running && transfer.stopWarning.hasPrefix("PostgreSQL undoes it, unless the file has statements"))
        transfer.stop()
        try await transfer.settled()
        #expect(transfer.aftermath == "PostgreSQL undid the restore, unless the file has statements that do not work inside a transaction. In that case, what it did before is still in “shop”.")
    }

    @Test func beforeTheFirstChangeItDoesNotInventAny() async throws {
        let fixture = try Fixture(FakeServer(tables), engine: .mysql)
        fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql))
        fixture.dumps.set(\.failures, [.restore: .connection("Connection refused.")])
        let transfer = try fixture.confirm(try await fixture.openDump())
        try await transfer.settled()
        #expect(transfer.aftermath == "It ended before it said that anything had changed in “shop”.")
    }

    @Test func anUnknownResultIsNotAFailure() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.failures, [.restore: .outcomeUnknown("The connection was lost during COMMIT.")])
        let transfer = try fixture.confirm(try await fixture.openDump())
        try await transfer.settled()
        #expect(transfer.title == "The result of the restore into “shop” is unknown")
        #expect(transfer.aftermath == "Look at what “shop” has before you restore it again.")
        #expect(try await entries(of: fixture).map(\.status) == [.outcomeUnknown])
    }

    // MARK: Stopping

    @Test func postgresStopsAtOnceAndTheOthersAsk() async throws {
        let fixture = try Fixture(FakeServer(tables))
        _ = fixture.dumps.hold(.restore)
        let transfer = try fixture.confirm(try await fixture.openDump())
        #expect(fixture.workspace.closingQuestion?.message == "A restore is still running and will be stopped. PostgreSQL undoes what it did.")
        transfer.askToStop()
        try await transfer.settled()
        #expect(transfer.phase == .stopped(nil) && transfer.aftermath == "PostgreSQL undid the whole restore, so “shop” is as it was.")
        #expect(try await entries(of: fixture).map(\.errorMessage) == [transfer.aftermath])
        #expect(try await entries(of: fixture).map(\.status) == [.cancelled])

        let other = try Fixture(FakeServer(tables), engine: .mysql)
        other.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql))
        let gate = other.dumps.hold(.restore)
        let running = try other.confirm(try await other.openDump())
        #expect(other.workspace.closingQuestion?.message == "A restore is still running and will be stopped. MySQL cannot undo what it already did.")
        running.askToStop()
        #expect(running.isAskingToStop && running.phase == .running)
        gate.open()
        try await running.settled()
        // It ended while the user was thinking.
        #expect(!running.isAskingToStop && running.tone == .success)
    }

    /// Redis answers with what it did instead of an error.
    @Test func whatWasDoneBeforeStoppingIsPartOfTheResult() async throws {
        let fixture = try Fixture(engine: .redis, database: "0")
        fixture.dumps.set(\.inspection, DumpInspection(format: .redisKeys, engine: .redis, items: 640))
        fixture.dumps.set(\.report, DumpReport(objects: 0, items: 12, bytes: 9, warnings: ["The restore was cancelled. 12 of 640 keys were restored and stay."]))
        fixture.dumps.set(\.ignoresCancellation, true)
        let gate = fixture.dumps.hold(.restore), draft = try await fixture.openDump()
        #expect(!draft.hasOwnership && draft.databaseTitle == "Database 0")
        let transfer = try fixture.confirm(draft)
        transfer.stop()
        gate.open()
        try await transfer.settled()
        #expect(transfer.title == "The restore into “Database 0” was stopped" && transfer.tone == .warning)
        #expect(transfer.summary.hasPrefix("1 warning · 12 keys · 9 bytes"))
        #expect(transfer.aftermath == "Redis cannot undo a restore, so anything it changed before is still in “Database 0”.")
        let entry = try #require(try await entries(of: fixture).first)
        #expect(entry.status == .cancelled && entry.rowCount == 12)
        #expect(entry.errorMessage?.hasSuffix("12 of 640 keys were restored and stay.") == true)
    }

    /// The server confirmed everything before it heard that the user stopped it. Its usual warnings do not make it a part.
    @Test func aRestoreThatReadTheWholeFileWasNotStopped() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.restore)
        fixture.dumps.set(\.ignoresCancellation, true)
        fixture.dumps.set(\.report, DumpReport(objects: 2, items: 9, bytes: 17, warnings: ["Owners and privileges were not restored."]))
        let transfer = try fixture.confirm(try await fixture.openDump())
        transfer.askToStop()
        #expect(transfer.phase == .stopping)
        gate.open()
        try await transfer.settled()
        #expect(transfer.title == "Restored shop.dump into “shop”" && transfer.tone == .warning && transfer.aftermath == nil)
        let entry = try #require(try await entries(of: fixture).first)
        #expect(entry.status == .succeeded && entry.errorMessage == "Owners and privileges were not restored.")
    }

    @Test func onlyOneRestoreAtATime() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.restore)
        let transfer = try fixture.confirm(try await fixture.openDump())
        #expect(!fixture.workspace.canPerform(.restore) && fixture.workspace.canPerform(.dump))
        gate.open()
        try await transfer.settled()
        #expect(fixture.workspace.canPerform(.restore))
    }

    /// The app can end in the middle of it.
    @Test func theHistoryKnowsAboutItFromTheStart() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.restore)
        try await fixture.start()
        fixture.workspace.context.history.load()
        try await until { fixture.workspace.context.history.entries.value != nil }
        let transfer = try fixture.confirm(try await fixture.openDump())
        let running = try #require(try await entries(of: fixture) { $0.status == .running }.first)
        #expect(running.kind == .restore && running.statement == "Restore shop.dump into “shop”" && running.duration == nil)
        gate.open()
        try await transfer.settled()
        #expect(try await entries(of: fixture).map(\.id) == [running.id])
        // The list of the window has it once.
        try await until { fixture.workspace.context.history.entries.value?.first?.status == .succeeded }
        #expect(fixture.workspace.context.history.entries.value?.count == 1)
    }

    // MARK: Hostile texts

    @Test func namesOfAFileShowAllTheirCharactersAndHaveALimit() {
        #expect("invoice\u{202E}gpj.dump".revealed(to: 100) == "invoice⟨U+202E⟩gpj.dump")
        #expect("a\nb".revealed(to: 100) == "a b")
        // One character for the eye, and a megabyte for the machine.
        let heavy = "e" + String(repeating: "\u{301}", count: 1 << 20)
        #expect(heavy.revealed(to: 50).unicodeScalars.count < 600)
        #expect("four".revealed(to: 3) == "fou…" && "four".revealed(to: 4) == "four")
    }

    @Test func absurdNumbersOfAServerStayInTheirLimits() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.restore)
        fixture.dumps.set(\.progress, [DumpProgress(current: String(repeating: "x", count: 5_000), completedObjects: .max, totalObjects: 2, bytes: .max, totalBytes: 1)])
        let transfer = try fixture.confirm(try await fixture.openDump())
        try await until { transfer.progress.bytes > 0 }
        #expect(transfer.fraction == 1 && transfer.summary.count < 200 && transfer.summary.contains("2 of 2 objects · 1 byte of 1 byte"))
        fixture.dumps.set(\.report, DumpReport(objects: -1, items: nil, bytes: -5))
        gate.open()
        try await transfer.settled()
        #expect(transfer.results.map(\.label) == ["Objects", "Read", "Duration"])
    }

    /// Checking a file of some gigabytes takes minutes, and a bar that stays at 0 looks like an app that hangs.
    @Test func nobodyKnowsHowFarTheCheckOfAFileIs() async throws {
        let fixture = try Fixture(FakeServer([.users()])), gate = fixture.dumps.hold(.restore)
        fixture.dumps.set(\.progress, [DumpProgress(current: "Checking the file", totalBytes: 4_200_000)])
        let transfer = try fixture.confirm(try await fixture.openDump())
        try await until { transfer.progress.current != nil }
        #expect(transfer.fraction == nil && transfer.summary == "Checking the file")
        gate.open()
        try await transfer.settled()
    }
}
