import DBCore
import DBStore
import Foundation
import Testing
@testable import DBApp

/// How the app ends: what it asks, and what it leaves behind.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct QuitTests {
    // MARK: Question

    @Test func asksOnlyWhenSomethingWouldBeLost() throws {
        #expect(QuitQuestion() == nil)
        #expect(QuitQuestion(queries: 1)?.message == "A query is still running and will be stopped.")
        #expect(QuitQuestion(requests: 1)?.message == "A statement that you approved for an agent is still running and will be stopped.")
        #expect(QuitQuestion(requests: 2)?.message == "2 statements that you approved for agents are still running and will be stopped.")
        let everything = try #require(QuitQuestion(changes: 2, queries: 3, requests: 1))
        #expect(everything.title == "Quit and discard 2 changes?" && everything.message.split(separator: "\n").count == 3)
        #expect(everything.notice.confirmation == "Discard changes" && QuitQuestion(requests: 1)?.notice.confirmation == "Quit")
        #expect(QuitQuestion(changes: 1)?.title == "Quit and discard 1 change?" && QuitQuestion(queries: 1)?.title == "Quit \(AppIdentity.appName)?")
    }

    @Test func saysWhatDumpsAndRestoresLeave() throws {
        #expect(QuitQuestion(dumps: 1)?.message == "A dump is still running and will be stopped. Its file will be deleted.")
        #expect(QuitQuestion(dumps: 2)?.message == "2 dumps are still running and will be stopped. Their files will be deleted.")
        #expect(QuitQuestion(restores: [.redis])?.message == "A restore is still running and will be stopped. Redis cannot undo what was already restored.")
        let postgres = "PostgreSQL undoes what it restored, unless the file has statements that do not work inside a transaction."
        #expect(QuitQuestion(restores: [.postgres])?.message == "A restore is still running and will be stopped. \(postgres)")
        #expect(QuitQuestion(restores: [.redis, .mysql, .postgres, .redis])?.message
            == "4 restores are still running and will be stopped. \(postgres) MySQL and Redis cannot undo what was already restored.")
        #expect(QuitQuestion(restores: [.sqlite])?.message == "A restore is still running and will be stopped. SQLite undoes what it restored.")
        #expect(QuitQuestion(restores: [.turso, .d1])?.message
            == "2 restores are still running and will be stopped. Cloudflare D1 goes on by itself with a file that it already has. Turso keeps the parts that it already saved.")
        #expect(QuitQuestion(queries: 1, dumps: 1, restores: [.mysql])?.message.split(separator: "\n").count == 3)
    }

    @Test func countsWhatTheUserAndTheAgentsRun() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop]), services = app.services
        await services.start()
        #expect(QuitQuestion(services) == nil)
        try await app.runSlowQuery(on: shop)
        #expect(QuitQuestion(services) == QuitQuestion(queries: 1))
        app.ask("DELETE FROM carts WHERE sleep", on: "shop")
        try await eventually("the agent runs") { app.server.journal.contains("running DELETE FROM carts WHERE sleep") }
        #expect(QuitQuestion(services) == QuitQuestion(queries: 1, requests: 1))
        // The same option turns off both.
        services.settings.confirmsStoppingQueries = false
        #expect(QuitQuestion(services) == nil)
        await services.stop()
    }

    // MARK: End

    /// The server only hears later than the 150 ms that the app used to wait.
    @Test func waitsForADistantServerBeforeItClosesTheTunnels() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop], server: RemoteServer(stopDelay: .milliseconds(600)))
        await app.services.start()
        try await app.runSlowQuery(on: shop)
        await app.services.stop()
        let entries = app.server.journal.entries, stopped = try #require(entries.firstIndex(of: "stopped SELECT pg_sleep(60)"))
        #expect(entries.last == "tunnels closed" && stopped < entries.endIndex - 1)
        #expect(entries.count { $0 == "opened" } == entries.count { $0 == "closed" })
        #expect(app.services.workspaces.all.isEmpty)
    }

    @Test func endsAtOnceWithoutAnythingRunning() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop])
        await app.services.start()
        app.services.workspaces.open(shop)
        app.services.workspaces.all[shop.id]?.start()
        try await eventually("it connects") { app.server.journal.contains("opened") }
        let start = ContinuousClock.now
        await app.services.stop()
        // Far from the 10 seconds that it would wait.
        #expect(ContinuousClock.now - start < .seconds(8))
        #expect(app.server.journal.entries == ["opened", "closed", "tunnels closed"])
    }

    // MARK: Record

    /// SEC-3: a statement that the user approved is always in the log.
    @Test func aStatementThatDoesNotStopInTimeLeavesARecord() async throws {
        let app = try await AppFixture([makeConnection()], server: RemoteServer(stopDelay: .seconds(60)), patience: .milliseconds(200))
        await app.services.start()
        app.ask("DELETE FROM carts WHERE sleep", on: "shop")
        try await eventually("the agent runs") { app.server.journal.contains("running DELETE FROM carts WHERE sleep") }
        // It was written before the statement ran, so a crash leaves it too.
        let running = try await app.activity()
        #expect(running.count == 1 && running.first?.status == .running && running.first?.statement == "DELETE FROM carts WHERE sleep")
        await app.services.stop()
        // The next time that the app opens, it is known that the statement did not end well.
        try await HistoryStore(url: app.folder.url.appending(path: StoreDatabase.defaultURL.lastPathComponent)).closeUnfinishedEntries("Ended.")
        let entries = try await app.activity(), entry = try #require(entries.first)
        #expect(entries.count == 1 && entry.status == .outcomeUnknown && entry.errorMessage == "Ended.")
        #expect(entry.connectionName == "Shop" && entry.wasAnswered && entry.details != nil)
    }

    @Test func theNextStartClosesWhatACrashLeft() async throws {
        let app = try await AppFixture(), history = HistoryStore(url: app.folder.url.appending(path: StoreDatabase.defaultURL.lastPathComponent))
        try await history.record(HistoryEntry(connectionID: UUID(), connectionName: "Shop", engine: .postgres, origin: .agent, statement: "DELETE FROM carts", status: .running))
        await app.services.start()
        let entry = try #require(try await app.activity().first)
        #expect(entry.status == .outcomeUnknown && entry.errorMessage == "\(AppIdentity.appName) ended while it was running.")
        await app.services.stop()
    }

    @Test func theRealEndReplacesThatRecord() async throws {
        let app = try await AppFixture([makeConnection()], server: RemoteServer(stopDelay: .milliseconds(300)))
        await app.services.start()
        app.ask("DELETE FROM carts WHERE sleep", on: "shop")
        try await eventually("the agent runs") { app.server.journal.contains("running DELETE FROM carts WHERE sleep") }
        await app.services.stop()
        let entries = try await app.activity()
        #expect(entries.count == 1 && entries.first?.status == .failed)
        #expect(app.services.approvedRequests.running.isEmpty)
    }

    @Test func aStatementThatEndsIsNotCountedAnyMore() async throws {
        let app = try await AppFixture([makeConnection()])
        await app.services.start()
        _ = try await app.ask("SELECT 1", on: "shop").value
        #expect(app.services.approvedRequests.running.isEmpty && QuitQuestion(app.services) == nil)
        await app.services.stop()
        #expect(try await app.activity().map(\.status) == [.succeeded])
    }
}
