import DBCore
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// Dumps from a window (DMP-1, DMP-4, DMP-11, DMP-12).
@MainActor
struct DumpTests {
    private let tables = [FakeTable.users(), .users(3, name: "orders"), .users(2, name: "products"), .view()]
    private let day = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())

    private func permissions(of url: URL) throws -> Int { try #require(try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int) }

    // MARK: The file

    @Test func theFileGetsItsNameOnlyWhenItIsComplete() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
        fixture.dumps.set(\.progress, [DumpProgress(current: "orders", completedObjects: 1, totalObjects: 4, bytes: 28)])
        let transfer = try await fixture.dump()
        try await until { transfer.progress.bytes > 0 }
        #expect(fixture.workspace.transfers.sheet == nil && transfer.isRunning)
        let partial = try #require(try fixture.dumpFiles.first)
        #expect(try fixture.dumpFiles.count == 1 && partial.hasPrefix(".shop.dump.") && partial.hasSuffix(".partial"))
        #expect(try permissions(of: fixture.folder.url.appending(path: partial)) == 0o600)
        #expect(transfer.fraction == 0.25 && transfer.summary == "orders · 1 of 4 objects · 28 bytes")

        gate.open()
        try await transfer.settled()
        #expect(try fixture.dumpFiles == ["shop.dump"])
        #expect(try permissions(of: transfer.url) == 0o600)
        #expect(try String(contentsOf: transfer.url, encoding: .utf8) == "-- PostgreSQL database dump\n")
        #expect(transfer.phase == .finished(DumpReport(objects: 3, items: 341, bytes: 28)))
        #expect(transfer.title == "Dumped “shop” to shop.dump" && transfer.tone == .success)
        #expect(transfer.summary.hasPrefix("3 objects · 341 rows · 28 bytes · "))
        fixture.workspace.showInFinder(transfer.url)
        #expect(fixture.finder.revealed == [transfer.url])
        fixture.workspace.transfers.dismiss(transfer)
        #expect(fixture.workspace.transfers.all.isEmpty)
    }

    @Test func aFailedDumpKeepsTheOldFileAndLeavesNoTrace() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let old = fixture.folder.url.appending(path: "shop.dump")
        try Data("yesterday".utf8).write(to: old)
        fixture.dumps.set(\.failures, [.dump: .server(ServerError(message: "permission denied for table orders", code: "42501"))])
        let transfer = try await fixture.dump()
        try await transfer.settled()
        #expect(transfer.phase == .failed(Failure("permission denied for table orders (42501)")))
        #expect(transfer.title == "The dump of “shop” failed" && transfer.tone == .danger)
        #expect(try fixture.dumpFiles == ["shop.dump"])
        #expect(try String(contentsOf: old, encoding: .utf8) == "yesterday")
        // Nobody must take the old file for the new one, nor believe that it is gone.
        #expect(transfer.consequence == "Nothing was saved. The part that was written is deleted, and a file that was already there with that name did not change.")
        #expect(!transfer.hasFile && transfer.fileLabel == "Destination")
        let entry = try await firstEntry(of: fixture)
        #expect(entry.status == .failed && entry.file?.path == old.path(percentEncoded: false) && entry.fileToShow == nil)

        fixture.dumps.set(\.failures, [:])
        let second = try await fixture.dump()
        try await second.settled()
        #expect(try String(contentsOf: old, encoding: .utf8) == "-- PostgreSQL database dump\n")
        #expect(second.consequence == nil && second.hasFile && second.fileLabel == "File")
        #expect(try await firstEntry(of: fixture) { $0.id == second.id }.fileToShow == old)
    }

    /// With a server that stops at once, and with one that ends its work before it hears about it.
    @Test(arguments: [false, true]) func aStoppedDumpLeavesNoFile(ignoresCancellation: Bool) async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
        fixture.dumps.set(\.ignoresCancellation, ignoresCancellation)
        let transfer = try await fixture.dump()
        try await until { try! !fixture.dumpFiles.isEmpty }
        transfer.askToStop()
        // Nothing is lost, so it does not ask.
        #expect(transfer.phase == .stopping && !transfer.isAskingToStop)
        if ignoresCancellation { gate.open() }
        try await transfer.settled()
        // The sheet may have been looking for the tools yet when it closed.
        #expect(transfer.phase == .stopped(nil) && fixture.dumps.cancelled.last == .dump)
        #expect(try fixture.dumpFiles == [])
        let entry = try await firstEntry(of: fixture)
        #expect(entry.status == .cancelled && entry.kind == .dump && entry.file?.bytes == nil)
    }

    /// The user can press the button at the very moment when the file gets its name.
    @Test func aCompleteDumpWithWarningsIsNeverAStoppedOne() async throws {
        let transfer = Transfer(.dump(DumpRequest(format: .sql)), connection: try Fixture().workspace.connection, database: "shop", url: URL(filePath: "/x.sql"))
        let gate = Gate(), report = DumpReport(objects: 1, bytes: 1, warnings: ["Something was left out."])
        transfer.run { _ in
            await gate.wait()
            return report
        } onEnd: { _ in }
        transfer.stop()
        gate.open()
        try await transfer.settled()
        #expect(transfer.phase == .finished(report) && transfer.tone == .warning)
    }

    @Test func aFolderThatCannotBeWrittenFailsBeforeAskingTheServer() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let transfer = try await fixture.dump(to: "missing/shop.dump")
        try await transfer.settled()
        guard case .failed(let failure) = transfer.phase else { return #expect(Bool(false), "It did not fail") }
        #expect(failure.message.hasPrefix("The file could not be created in “missing”"))
        #expect(fixture.dumps.dumped.isEmpty)
    }

    @Test func whatTheCopyLeavesOutIsAWarning() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.report, DumpReport(objects: 2, items: 10, bytes: 28, warnings: ["The table “audit” was left out: permission denied."]))
        let transfer = try await fixture.dump()
        try await transfer.settled()
        #expect(transfer.tone == .warning && transfer.summary.hasPrefix("1 warning · 2 objects"))
        #expect(transfer.warnings == ["The table “audit” was left out: permission denied."])
        // Also later: a copy that is not complete never looks like one that is.
        let entry = try await firstEntry(of: fixture)
        #expect(entry.status == .succeeded && entry.errorMessage == "The table “audit” was left out: permission denied.")
    }

    // MARK: What to dump

    @Test func theWholeDatabaseIsTheFirstChoice() async throws {
        let fixture = try Fixture(FakeServer(tables, others: ["analytics": tables]), safeMode: .readOnly)
        try await fixture.start()
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.link.database == "analytics" && !fixture.workspace.isChangingDatabase }
        // Also with a connection that can only read (DMP-3).
        try await fixture.dump().settled()
        let dumped = try #require(fixture.dumps.dumped.first)
        #expect(dumped.request == DumpRequest(format: .postgresCustom))
        #expect(dumped.config.database == "analytics")
        #expect(fixture.saveLocation.suggestion == "analytics-\(day).dump")
    }

    @Test func onlyTheChosenTables() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        fixture.saveLocation.url = fixture.folder.url.appending(path: "some.sql")
        fixture.workspace.askForDump(of: [fixture.ref("orders")])
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        #expect(draft.scope == .objects && draft.chosen == [fixture.ref("orders")])
        #expect(draft.suggestedName(for: draft.request) == "shop-orders-\(day).dump")
        draft.search = "user"
        #expect(draft.found.map(\.ref.name) == ["users", "active_users"])
        draft.choose(fixture.ref("active_users"), true)
        draft.choose(fixture.ref("orders"), false)
        draft.choose(fixture.ref("users"), true)
        (draft.format, draft.content) = (.sql, .dataOnly)
        #expect(!fixture.workspace.canPerform(.dump) && !fixture.workspace.canPerform(.closeTab))
        draft.save()
        try await until { !fixture.workspace.transfers.all.isEmpty }
        let transfer = fixture.workspace.transfers.all[0]
        try await transfer.settled()
        #expect(fixture.dumps.dumped.first?.request == DumpRequest(format: .sql, objects: [fixture.ref("active_users"), fixture.ref("users")], content: .dataOnly))
        #expect(transfer.title == "Dumped 2 objects of “shop” to some.sql")
        #expect(try await firstEntry(of: fixture).statement == "Dump “shop” to some.sql, data only: public.active_users, public.users")
    }

    @Test func tablesOfOtherSchemasCanBeChosen() async throws {
        var log = FakeTable.log()
        log.structure.ref.schema = "audit"
        let fixture = try Fixture(FakeServer(tables + [log]))
        try await fixture.start()
        fixture.workspace.perform(.dump)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        try await until { !draft.isLoadingObjects }
        #expect(draft.objects.map { draft.title(of: $0.ref) } == ["active_users", "orders", "products", "users", "audit.log"])
    }

    @Test func nothingChosenIsAMistake() async throws {
        let fixture = try Fixture(FakeServer(tables))
        await #expect(throws: Failure("Choose at least one table.")) { try await fixture.dump { $0.scope = .objects } }
        #expect(fixture.saveLocation.suggestion == nil)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "The sheet closed") }
        draft.scope = .database
        #expect(draft.problem == nil)
        // Cancelling the panel goes back to the sheet.
        fixture.saveLocation.url = nil
        draft.save()
        try await until { fixture.saveLocation.suggestion != nil }
        await settle()
        #expect(fixture.workspace.transfers.sheet != nil && fixture.workspace.transfers.all.isEmpty)
        fixture.workspace.transfers.closeSheet()
        #expect(fixture.workspace.canPerform(.dump))
    }

    @Test func theNameOfTheFileIsSafe() async throws {
        let fixture = try Fixture(FakeServer(tables), database: "..a/b:c\u{202E}\nd")
        fixture.workspace.perform(.dump)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        #expect(draft.suggestedName(for: DumpRequest(format: .sql)) == "a-b-c-d-\(day).sql")
        let long = ObjectRef(name: String(repeating: "ñ", count: 300))
        #expect(draft.suggestedName(for: DumpRequest(format: .sql, objects: [long])).utf8.count < 200)
    }

    // MARK: Engines

    @Test func aMissingToolIsExplainedAndCanBeLookedForAgain() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let missing = "There is no pg_dump 17 on this Mac. Install it with “brew install postgresql@17”."
        fixture.dumps.set(\.unavailable, [.postgresCustom: missing, .sql: missing])
        try await fixture.start()
        fixture.workspace.perform(.dump)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        try await until { !draft.tools.isChecking }
        #expect(draft.toolProblem == missing && missing.quotedCommand == "brew install postgresql@17")
        draft.save()
        await settle()
        #expect(fixture.saveLocation.suggestion == nil)
        fixture.dumps.set(\.unavailable, [:])
        draft.checkTools()
        try await until { draft.toolProblem == nil }
        #expect("Read “the guide” first".quotedCommand == nil)
    }

    /// To know it, the app may have to ask the server for its version first.
    @Test func aToolThatIsMissingStopsAlsoAfterTheFileWasChosen() async throws {
        let fixture = try Fixture(FakeServer(tables)), check = fixture.dumps.hold(.availability), panel = Gate()
        fixture.dumps.set(\.unavailable, [.postgresCustom: "There is no pg_dump."])
        fixture.saveLocation.url = fixture.folder.url.appending(path: "shop.dump")
        fixture.saveLocation.gate = panel
        try await fixture.start()
        fixture.workspace.perform(.dump)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        draft.save()
        try await until { fixture.saveLocation.suggestion != nil }
        check.open()
        try await until { draft.toolProblem != nil }
        panel.open()
        await settle()
        #expect(fixture.workspace.transfers.all.isEmpty && fixture.workspace.transfers.sheet != nil)
    }

    @Test func aListThatCannotBeReadSaysWhy() async throws {
        let server = FakeServer(tables)
        server.fail(.listObjects, .server(ServerError(message: "permission denied for schema public")))
        let fixture = try Fixture(server)
        try await fixture.start()
        fixture.workspace.perform(.dump)
        guard case .dump(let draft)? = fixture.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
        try await until { !draft.isLoadingObjects }
        #expect(draft.objects.isEmpty && draft.listFailure == Failure("permission denied for schema public"))
        // The whole database does not need the list.
        draft.save()
        #expect(draft.problem == nil)
    }

    @Test func memcachedSaysWhyItHasNoDumps() async throws {
        let fixture = try Fixture(engine: .memcached)
        for command in [WorkspaceCommand.dump, .restore] {
            fixture.workspace.failure = nil
            fixture.workspace.perform(command)
            #expect(fixture.workspace.failure?.message == "Memcached has no dumps")
            #expect(fixture.workspace.transfers.sheet == nil && fixture.files.questions == 0)
        }
    }

    @Test func redisCopiesAllItsKeys() async throws {
        let fixture = try Fixture(engine: .redis, database: nil)
        fixture.dumps.set(\.report, DumpReport(objects: 0, items: 640, bytes: 28))
        let transfer = try await fixture.dump(to: "keys.redisdump") {
            #expect(!$0.hasParts && $0.formats == [.redisKeys])
            // They mean nothing here, so they are not sent.
            ($0.scope, $0.content) = (.objects, .dataOnly)
        }
        try await transfer.settled()
        #expect(fixture.dumps.dumped.first?.request == DumpRequest(format: .redisKeys))
        #expect(fixture.dumps.dumped.first?.config.database == "0")
        #expect(fixture.saveLocation.suggestion == "Shop-0-\(day).redisdump")
        #expect(transfer.summary.hasPrefix("640 keys · 28 bytes"))
    }

    @Test func aWindowWithoutDatabaseAsksForOne() async throws {
        let fixture = try Fixture(FakeServer(tables), engine: .mysql, database: nil)
        fixture.workspace.perform(.dump)
        #expect(fixture.workspace.failure?.message == "There is no connection yet")
        try await fixture.start()
        fixture.workspace.perform(.dump)
        #expect(fixture.workspace.failure?.message == "Choose a database first")
        #expect(fixture.workspace.transfers.sheet == nil)
    }

    @Test func anotherDatabaseOfMongoDBKeepsTheOneOfTheLogin() throws {
        let config = ConnectionConfig(name: "Shop", engine: .mongodb, hosts: [HostPort(host: "db", port: 27_017)], database: "shop")
        #expect(config.forDump(of: "shop").options.isEmpty)
        #expect(config.forDump(of: "logs").options == ["authSource": "shop"] && config.forDump(of: "logs").database == "logs")
        var explicit = config
        explicit.options = ["AuthSource": "admin"]
        #expect(explicit.forDump(of: "logs").options == ["AuthSource": "admin"])
        explicit = config
        explicit.database = nil
        #expect(explicit.forDump(of: "logs").options == ["authSource": "admin"])
    }

    @Test func withoutTheServicesThereAreNoDumps() throws {
        let fixture = try Fixture()
        let services = WorkspaceServices(provider: fixture.server, settings: fixture.settings, history: fixture.history, savedQueries: fixture.savedQueries, drafts: fixture.drafts)
        let workspace = WorkspaceModel(connection: fixture.workspace.connection, services: services)
        #expect(!workspace.canPerform(.dump) && !workspace.canPerform(.restore))
    }

    // MARK: Meanwhile

    @Test func theOtherTabsKeepWorking() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
        let transfer = try await fixture.dump()
        try await fixture.open("orders")
        let query = try await fixture.query("SELECT * FROM users")
        try await fixture.run(query)
        #expect(query.selectedResult?.set.rows.count == 12 && transfer.isRunning)

        // Another dump can run too, but not to the same file.
        fixture.dumps.state.withLock { $0.gates[.dump] = nil }
        await #expect(throws: Failure("Another dump is writing “shop.dump”. Choose another name.")) { try await fixture.dump() }
        fixture.workspace.transfers.closeSheet()
        try await fixture.dump(to: "other.dump").settled()
        #expect(transfer.isRunning && fixture.workspace.transfers.all.count == 2)
        fixture.workspace.transfers.dismiss(transfer)
        #expect(fixture.workspace.transfers.all.count == 2)
        gate.open()
        try await transfer.settled()
        #expect(try fixture.dumpFiles == ["other.dump", "shop.dump"])
    }

    /// The one that can be stopped has to be in sight, whatever ended after it started.
    @Test func whatRunsGoesLastInTheBar() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump), transfers = fixture.workspace.transfers
        let running = try await fixture.dump(to: "large.dump")
        #expect(transfers.overview(maximumVisible: 3) == nil)
        // The first one waits there already.
        try await until { fixture.dumps.state.withLock { $0.gates.isEmpty } }
        for name in ["1.dump", "2.dump", "3.dump"] { try await fixture.dump(to: name).settled() }
        #expect(transfers.inBar.map(\.fileName) == ["1.dump", "2.dump", "3.dump", "large.dump"])
        #expect(transfers.all.map(\.fileName) == ["large.dump", "1.dump", "2.dump", "3.dump"])
        #expect(transfers.overview(maximumVisible: 3) == "4 dumps and restores · 1 running")
        gate.open()
        try await running.settled()
        #expect(transfers.overview(maximumVisible: 3) == "4 dumps and restores")
    }

    @Test func closingTheWindowAsksAndThenDeletesTheFileAtOnce() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
        fixture.dumps.set(\.ignoresCancellation, true)
        try await fixture.dump()
        try await until { try! !fixture.dumpFiles.isEmpty }
        #expect(fixture.workspace.runningQueryCount == 1 && fixture.workspace.runningTransferCount == 1)
        #expect(fixture.workspace.closingQuestion == .init(title: "Close the window?", message: "A dump is still running and will be stopped. Its file will be deleted.", action: "Close window"))
        fixture.settings.confirmsStoppingQueries = false
        #expect(fixture.workspace.closingQuestion == nil)
        fixture.workspace.close()
        // The server did not stop yet, and the app may be about to end.
        #expect(try fixture.dumpFiles == [])
        #expect(fixture.workspace.runningQueryCount == 0)
        gate.open()
        let entry = try await firstEntry(of: fixture)
        #expect(entry.status == .cancelled)
        #expect(try fixture.dumpFiles == [])
    }

    @Test func editingTheConnectionDoesNotTouchWhatRuns() async throws {
        let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
        let transfer = try await fixture.dump()
        fixture.workspace.perform(.dump)
        var connection = fixture.workspace.connection
        connection.name = "Renamed"
        fixture.workspace.update(connection)
        #expect(fixture.workspace.transfers.sheet != nil)
        connection.hosts = [HostPort(host: "other.example.com", port: 5432)]
        fixture.workspace.update(connection)
        // The sheet was about the old place.
        #expect(fixture.workspace.transfers.sheet == nil)
        gate.open()
        try await transfer.settled()
        #expect(transfer.connection.name == "Shop" && fixture.dumps.dumped.map(\.config.primaryHost?.host) == ["db.example.com"])
        #expect(try fixture.dumpFiles == ["shop.dump"])
    }

    // MARK: History

    /// Entries are written without waiting for them.
    private func firstEntry(of fixture: Fixture, where condition: (HistoryEntry) -> Bool = { $0.status != .running }) async throws -> HistoryEntry {
        for _ in 0..<500 {
            if let entry = try await fixture.entries.first(where: condition) { return entry }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Failure("There is no entry in the history.")
    }

    @Test func theHistoryHasTheFile() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let transfer = try await fixture.dump()
        try await transfer.settled()
        let entry = try await firstEntry(of: fixture)
        #expect(entry.kind == .dump && entry.origin == .user && entry.status == .succeeded && entry.rowCount == 341 && entry.database == "shop")
        #expect(entry.statement == "Dump “shop” to shop.dump")
        #expect(entry.file == HistoryFile(path: transfer.url.path(percentEncoded: false), bytes: 28))
        // There is no statement to open.
        fixture.workspace.open(entry)
        #expect(fixture.workspace.tabs.isEmpty)
        try FileManager.default.removeItem(at: transfer.url)
        fixture.workspace.showInFinder(transfer.url)
        #expect(fixture.workspace.failure?.message == "The file is not there any more" && fixture.finder.revealed.isEmpty)
    }

    @Test func theHistoryHasNeitherServersNorUsers() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.dumps.set(\.failures, [.dump: .connection("Could not connect to db.example.com:5432.")])
        try await fixture.dump().settled()
        let entry = try await firstEntry(of: fixture)
        #expect(entry.status == .failed && entry.errorMessage?.contains("db.example.com") == false)
    }
}

@MainActor @Suite struct ServiceConnectionTests {
    /// The user asks for the dump. The login of agents may see less, and a dump that lacks tables would not say it.
    @Test func aDumpOfTheUserNeverUsesTheLoginOfAgents() {
        var config = ConnectionConfig(name: "Shop", engine: .postgres, hosts: [HostPort(host: "db", port: 5432)], username: "ada", password: "hunter2", database: "shop")
        config.agentCredentials = AgentCredentials(username: "agent", password: "agent-secret")
        let dumped = config.forDump(of: "logs")
        #expect(dumped.username == "ada" && dumped.password == "hunter2" && dumped.agentCredentials == nil && dumped.database == "logs")
        #expect(dumped.forSession(.agent(readOnly: true)).username == "ada")
    }

    @Test func anotherFileIsAnotherPlace() throws {
        let fixture = try Fixture(engine: .sqlite, database: nil), context = fixture.workspace.context
        var first = fixture.workspace.connection
        (first.hosts, first.service, first.password) = ([], .file(SQLiteFile(path: "/a.db")), "first")
        context.move(to: first)
        var second = first
        (second.service, second.password, second.name) = (.file(SQLiteFile(path: "/b.db")), "second", "New name")
        // Until the open work has an answer, the window stays in the old file and with its password.
        #expect(!context.takeSettings(of: second))
        #expect(context.connection.service == first.service && context.connection.password == "first" && context.connection.name == "New name")

        var certified = first
        certified.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data([1]))
        #expect(context.takeSettings(of: certified) && context.connection.tls.clientIdentity != nil)
    }
}
