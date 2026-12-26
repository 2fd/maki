import DBCore
import DBDrivers
import Darwin
import Foundation
import SwiftUI
import System
import Testing
@testable import DBAgent
@testable import DBApp
@testable import DBApprovalUI
@testable import DBWorkspaceUI

/// What files, D1 and BigQuery need from the app as a whole.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ServiceTests {
    private static let d1 = makeService(.d1(D1Database(accountID: "0123456789abcdef0123456789abcdef", databaseID: "11111111-2222-4333-8444-555555555555")))

    // MARK: Cost and guarantees (BQ-2, D14)

    /// The panel shows them because the app asks the session, through everything that is in between.
    @Test func theUserSeesTheCostAndWhoGuaranteesIt() async throws {
        let warehouse = makeService(.bigQuery(BigQueryProject(project: "acme")), "Warehouse"), app = try await AppFixture([warehouse]), services = app.services
        app.presenter.isUserAway = true
        await services.start()
        let reply = app.ask("SELECT id FROM shop.orders", on: "warehouse")
        try await eventually("the panel asks") { app.presenter.model != nil }
        let content = try #require(app.presenter.model?.content)
        #expect(content.cost == CostContent(RemoteWarehouse.estimate) && content.guarantee?.isByServer == true)
        #expect(app.server.journal.contains("estimated SELECT id FROM shop.orders") && !app.server.journal.contains("running SELECT id FROM shop.orders"))
        await services.stop()
        _ = await reply.result
    }

    // MARK: A read that changed the database (D1-2)

    @Test func anAlarmPausesTheAgentsAndTellsTheUser() async throws {
        let app = try await AppFixture([Self.d1]), services = app.services
        var shown: [WindowID] = []
        services.windows.connect { shown.append($0) }
        await services.start()
        let error = await #expect(throws: AgentError.self) { try await app.ask("SELECT changes_data()", on: "edge").value }
        #expect(error?.code == .serverError && services.policies.policy.isPaused)
        try await eventually("the user hears about it") { !app.panels.notices.isEmpty }
        let notice = try #require(app.panels.notices.first)
        #expect(notice.title == "The CLI mode is paused" && notice.message.contains("“Edge”") && !notice.isDestructive)
        try await eventually("the activity opens") { shown == [.activity] }
        #expect(menu(services)["Why the CLI mode is paused…"]?.isEnabled == true)
        await #expect(throws: AgentError.self) { try await app.ask("SELECT 1", on: "edge").value }

        try await services.policies.update { $0.isPaused = false }
        #expect(menu(services)["Why the CLI mode is paused…"] == nil)
        await services.stop()
        #expect(app.panels.notices.count == 1)
    }

    /// LOCK-3: it has the name of a connection.
    @Test func whileLockedAnAlarmWaits() async throws {
        let app = try await AppFixture([Self.d1], isLocked: true), services = app.services
        await services.start()
        await services.policies.pause(because: AgentAlarm(.readChangedDatabase, connectionName: "Edge", requestID: UUID()))
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.panels.notices.isEmpty && menu(services)["Why the CLI mode is paused…"]?.isEnabled == false)
        #expect(await services.lock.unlock())
        try await eventually("the user hears about it") { app.panels.notices.count == 1 }
        await services.stop()
    }

    /// The user already heard about it, and the settings still say it.
    @Test func anAlarmOfAnotherDayDoesNotInterrupt() async throws {
        let app = try await AppFixture([Self.d1]), services = app.services
        await services.start()
        await services.policies.pause(because: AgentAlarm(.readChangedDatabase, date: .now.addingTimeInterval(-86_400), connectionName: "Edge", requestID: UUID()))
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.panels.notices.isEmpty && menu(services)["Why the CLI mode is paused…"] != nil)
        await services.stop()
    }

    private func menu(_ services: AppServices) -> [String: NSMenuItem] {
        let menu = NSHostingMenu(rootView: AppItems(services: services))
        menu.update()
        return Dictionary(menu.items.filter { !$0.isSeparatorItem }.map { ($0.title, $0) }) { first, _ in first }
    }

    // MARK: A file that is open as a database (LITE-3)

    /// Closing any of its descriptors would take away the locks of the session, so they stay until it ends.
    @Test(arguments: [false, true]) func aFileThatIsAnOpenDatabaseIsNotClosed(isOfAgent: Bool) async throws {
        let shop = makeConnection(engine: .mysql), app = try await AppFixture([shop]), services = app.services, url = try app.file("notes.db", "")
        await services.start()
        let session = try await SessionFactory().openSession(for: makeService(.file(SQLiteFile(path: url.path(percentEncoded: false))), "Notes"), purpose: .interactive(readOnly: false))
        _ = try await session.execute("CREATE TABLE notes (body TEXT)", options: ExecuteOptions())
        let before = try descriptors(of: url)
        #expect(before > 0)

        // It is not for this server, which is known only after reading it.
        if isOfAgent {
            let file = try FileDescriptor.open(url.path(percentEncoded: false), .readOnly)
            await #expect(throws: AgentError.self) { try await app.ask(.restore(RestoreOptions()), on: "shop", with: file).value }
        } else {
            let window = try await app.window(of: shop)
            app.panels.url = url
            window.perform(.restore)
            try await eventually("the file is read") { if case .restore(let draft)? = window.transfers.sheet, case .unreadable = draft.phase { true } else { false } }
        }
        #expect(try descriptors(of: url) == before + 1)
        await session.close()
        try await eventually("nothing has it open") { try descriptors(of: url) == 0 }
        await services.stop()
    }

    /// How many this process has.
    private func descriptors(of url: URL) throws -> Int {
        var file = stat()
        try #require(stat(url.path(percentEncoded: false), &file) == 0)
        return (0..<getdtablesize()).count { descriptor in
            var other = stat()
            return fstat(descriptor, &other) == 0 && other.st_ino == file.st_ino && other.st_dev == file.st_dev
        }
    }

    // MARK: Dumps

    /// LITE-*, DMP-14, DMP-15 through the whole app, with the real SQLite.
    @Test func aFileIsDumpedAndRestored() async throws {
        let folder = try TemporaryFolder(), sessions = SessionFactory()
        func notes(_ name: String) throws -> ConnectionConfig {
            let path = folder.url.appending(path: name).path(percentEncoded: false)
            try FileDescriptor.open(path, .writeOnly, options: .create, permissions: .ownerReadWrite).close()
            return makeService(.file(SQLiteFile(path: path)), name, access: .readWrite)
        }
        let source = try notes("source.db"), target = try notes("target.db")
        let session = try await sessions.openSession(for: source, purpose: .interactive(readOnly: false))
        _ = try await session.execute("CREATE TABLE notes (body TEXT); INSERT INTO notes VALUES ('kept')", options: ExecuteOptions())
        await session.close()

        let app = try await AppFixture([source, target], sessions: sessions)
        await app.services.start()
        let url = app.folder.url.appending(path: "notes.sql"), window = try await app.window(of: source)
        app.panels.url = url
        window.perform(.dump)
        guard case .dump(let draft)? = window.transfers.sheet else { throw NeverHappened(description: "The sheet did not open") }
        #expect(draft.format == .sqliteDatabase)
        draft.format = .sql
        draft.save()
        try await eventually("it ends") { window.transfers.all.last?.isRunning == false }
        #expect(window.transfers.all.last?.report?.objects == 1, "\(String(describing: window.transfers.all.last?.phase))")

        let other = try await app.window(of: target), restore = try await app.openDump(at: url, in: other)
        restore.confirm()
        try await eventually("it ends") { other.transfers.all.last?.isRunning == false }
        await app.services.stop()
        let copy = try await sessions.openSession(for: target, purpose: .agent(readOnly: true))
        #expect(try await copy.execute("SELECT body FROM notes", options: ExecuteOptions()).first?.rows == [[.text("kept")]])
        await copy.close()
    }
}
