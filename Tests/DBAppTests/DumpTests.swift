import DBCore
import DBStore
import Darwin
import Foundation
import System
import Testing
@testable import DBAgent
@testable import DBApp
@testable import DBApprovalUI
@testable import DBWorkspaceUI

/// Dumps and restores through the whole app: the windows and the agents use the same service, over sessions that the app knows.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct DumpTests {
    private let shop = makeConnection(engine: .mysql)

    private func contents(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func names(in folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) }

    // MARK: Windows

    @Test func aWindowDumps() async throws {
        let app = try await AppFixture([shop]), url = app.folder.url.appending(path: "shop.sql")
        await app.services.start()
        let window = try await app.window(of: shop), dump = try await app.dump(from: window, to: url)
        try await eventually("it ends") { !dump.isRunning }
        #expect(dump.report == DumpReport(objects: 1, items: 1, bytes: Int64(RemoteTables.dump.utf8.count)))
        #expect(try contents(url) == RemoteTables.dump)
        // Its session is not the one of the window, and it is closed.
        #expect(app.server.journal.entries.suffix(3) == ["opened", "running dump", "closed"])
        await app.services.stop()
        let entry = try #require(try await app.activity(of: .user).first)
        #expect(entry.kind == .dump && entry.status == .succeeded && entry.rowCount == 1)
        #expect(entry.file == HistoryFile(path: url.path(percentEncoded: false), bytes: Int64(RemoteTables.dump.utf8.count)))
    }

    /// DMP-6.
    @Test func aWindowRestoresWhatTheUserSaw() async throws {
        let app = try await AppFixture([shop]), url = try app.file("shop.sql")
        await app.services.start()
        let window = try await app.window(of: shop), draft = try await app.openDump(at: url, in: window)
        guard case .ready(let inspection, _) = draft.phase else { return #expect(Bool(false)) }
        #expect(inspection.engine == .mysql && inspection.objects == ["carts"])
        try Data("DROP DATABASE shop;".utf8).write(to: url)
        // The copy has no name, so nobody can open it.
        #expect(try names(in: app.folder.url.appending(path: "restores")).isEmpty)
        draft.confirm()
        let restore = try #require(window.transfers.all.last)
        try await eventually("it ends") { !restore.isRunning }
        #expect(app.server.journal.contains("restored \(RemoteTables.dump)"))
        await app.services.stop()
        #expect(try await app.activity(of: .user).map(\.status) == [.succeeded])
    }

    // MARK: Agents

    @Test func anAgentDumps() async throws {
        let app = try await AppFixture([shop]), url = app.folder.url.appending(path: "agent.sql.partial")
        await app.services.start()
        let file = try FileDescriptor.open(url.path(percentEncoded: false), .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        guard case .transfer(let transfer) = try await app.ask(.dump(format: nil, objects: nil, content: .structureAndData), on: "shop", with: file).value else { return #expect(Bool(false)) }
        #expect(transfer.format == .sql && transfer.items == 1)
        #expect(try contents(url) == RemoteTables.dump)
        #expect(app.server.journal.entries == ["opened", "running dump", "closed"] && app.services.approvedRequests.running.isEmpty)
        await app.services.stop()
        #expect(try await app.activity().map(\.kind) == [.dump])
    }

    @Test func anAgentRestores() async throws {
        let app = try await AppFixture([shop]), url = try app.file("shop.sql")
        await app.services.start()
        let file = try FileDescriptor.open(url.path(percentEncoded: false), .readOnly)
        guard case .transfer(let transfer) = try await app.ask(.restore(RestoreOptions()), on: "shop", with: file).value else { return #expect(Bool(false)) }
        #expect(transfer.bytes == Int64(RemoteTables.dump.utf8.count) && app.server.journal.contains("restored \(RemoteTables.dump)"))
        await app.services.stop()
        #expect(try await app.activity().map(\.status) == [.succeeded])
    }

    /// DMP-11: from the window of the activity, without quitting the app.
    @Test(arguments: [false, true]) func theUserStopsWhatAnAgentRuns(isRestore: Bool) async throws {
        let app = try await AppFixture([shop], server: RemoteServer(holdsDumps: true)), services = app.services, url = try app.file("agent.sql", isRestore ? RemoteTables.dump : "")
        await services.start()
        let file = try FileDescriptor.open(url.path(percentEncoded: false), isRestore ? .readOnly : .writeOnly), kind = isRestore ? "restore" : "dump"
        let reply = app.ask(isRestore ? .restore(RestoreOptions()) : .dump(format: nil, objects: nil, content: .structureAndData), on: "shop", with: file)
        try await eventually("it runs") { app.server.journal.contains("running \(kind) sleep") }
        await services.activity.load()
        let item = try #require(services.activity.items.first), running = try #require(services.activity.running)
        #expect(item.entry.status == .running && item.entry.database == "shop" && running.stopState(of: item.id) == .available)
        running.stop(item.id)
        // The one who asked for it knows that it was not a failure.
        let error = await #expect(throws: AgentError.self) { try await reply.value }
        #expect(error?.code == (isRestore ? .outcomeUnknown : .stoppedByUser) && error?.message.hasPrefix("The user stopped the \(kind) in \(AppIdentity.appName).") == true)
        #expect(app.server.journal.contains("stopped \(kind) sleep") && services.approvedRequests.running.isEmpty)
        await services.stop()
        let entry = try #require(try await app.activity().first)
        #expect(ActivityItem(entry).outcome.title == "Stopped" && entry.id == item.id && entry.errorMessage == nil && entry.database == "shop")
    }

    /// Two that ask for the same are still two requests.
    @Test func anEqualDumpOfAnotherAgentGoesOn() async throws {
        let app = try await AppFixture([shop], server: RemoteServer(holdsDumps: true)), services = app.services, journal = app.server.journal
        await services.start()
        for name in ["a.sql", "b.sql"] {
            let file = try FileDescriptor.open(try app.file(name, "").path(percentEncoded: false), .writeOnly)
            app.ask(.dump(format: nil, objects: nil, content: .structureAndData), on: "shop", with: file)
        }
        try await eventually("both run") { journal.entries.count { $0 == "running dump sleep" } == 2 }
        await services.activity.load()
        let items = services.activity.items, running = try #require(services.activity.running)
        try #require(items.count == 2)
        running.stop(items[0].id)
        try await eventually("one ends") { services.approvedRequests.running.count == 1 }
        #expect(running.stopState(of: items[0].id) == nil && running.stopState(of: items[1].id) == .available)
        #expect(journal.entries.count { $0 == "stopped dump sleep" } == 1)
        await services.stop()
    }

    /// What a crash could leave of the copies.
    @Test func leftoversAreDeletedAtLaunch() async throws {
        let app = try await AppFixture(), folder = app.folder.url.appending(path: "restores")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("rows".utf8).write(to: folder.appending(path: UUID().uuidString))
        await app.services.start()
        try await eventually("it is deleted") { try names(in: folder).isEmpty }
        await app.services.stop()
    }

    // MARK: End

    @Test func theQuestionTellsThemFromQueries() async throws {
        let app = try await AppFixture([shop], server: RemoteServer(holdsDumps: true)), services = app.services
        await services.start()
        let window = try await app.window(of: shop)
        _ = try await app.dump(from: window, to: app.folder.url.appending(path: "shop.sql"))
        #expect(QuitQuestion(services) == QuitQuestion(dumps: 1))
        try await app.openDump(at: try app.file("old.sql"), in: window).confirm()
        #expect(QuitQuestion(services) == QuitQuestion(dumps: 1, restores: [.mysql]))
        let file = try FileDescriptor.open(try app.file("agent.sql").path(percentEncoded: false), .readOnly)
        app.ask(.restore(RestoreOptions()), on: "shop", with: file)
        try await eventually("the agent restores") { services.approvedRequests.running == [.restore(.mysql)] }
        #expect(QuitQuestion(services) == QuitQuestion(dumps: 1, restores: [.mysql, .mysql]))
        services.settings.confirmsStoppingQueries = false
        #expect(QuitQuestion(services) == nil)
        await services.stop()
        #expect(QuitQuestion(services) == nil)
    }

    /// ENG-3, DMP-11: the server knows that it has to stop before its tunnel closes.
    @Test func quittingWaitsUntilTheServerStops() async throws {
        let app = try await AppFixture([shop], server: RemoteServer(stopDelay: .milliseconds(500), holdsDumps: true)), url = app.folder.url.appending(path: "shop.sql")
        await app.services.start()
        let window = try await app.window(of: shop)
        _ = try await app.dump(from: window, to: url)
        try await app.openDump(at: try app.file("old.sql"), in: window).confirm()
        try await eventually("both run") { app.server.journal.contains("running dump sleep") && app.server.journal.contains("running restore sleep") }
        await app.services.stop()
        let entries = app.server.journal.entries
        #expect(entries.last == "tunnels closed" && entries.contains("stopped dump sleep") && entries.contains("stopped restore sleep"))
        #expect(entries.count { $0 == "opened" } == entries.count { $0 == "closed" })
        // Neither the dump nor the part of it that was written.
        #expect(try names(in: app.folder.url).filter { $0.contains("shop.sql") }.isEmpty)
        // At once, and not the next time that the app opens, when nobody knows it any more.
        let history = try await app.activity(of: .user)
        #expect(history.map(\.status) == [.cancelled, .cancelled] && Set(history.map(\.kind)) == [.dump, .restore])
    }

    @Test func aServerThatDoesNotStopIsNotWaitedForForever() async throws {
        let app = try await AppFixture([shop], server: RemoteServer(stopDelay: .seconds(60), holdsDumps: true), patience: .milliseconds(200)), url = app.folder.url.appending(path: "shop.sql")
        await app.services.start()
        _ = try await app.dump(from: try await app.window(of: shop), to: url)
        try await eventually("it runs") { app.server.journal.contains("running dump sleep") }
        let start = ContinuousClock.now
        await app.services.stop()
        #expect(ContinuousClock.now - start < .seconds(20))
        #expect(try names(in: app.folder.url).filter { $0.contains("shop.sql") }.isEmpty)
    }
}
