import DBCore
import DBMemcached
import DBMongo
import DBMySQL
import DBPostgres
import DBRedis
import Foundation
import System
import Testing
@testable import DBApp
@testable import DBDrivers

/// Closing a session waits until the server stopped what was running.
@Suite(.timeLimit(.minutes(1)))
struct SessionTests {
    private func registry(_ server: RemoteServer, patience: Duration = .seconds(10)) -> SessionRegistry { SessionRegistry(server, patience: patience) }

    private func start(_ text: String, in session: any DatabaseSession) -> Task<DBError?, Never> {
        Task { do { _ = try await session.execute(text, options: ExecuteOptions()); return nil } catch { return error as? DBError } }
    }

    @Test func closingWaitsForTheServerToStop() async throws {
        let server = RemoteServer(stopDelay: .milliseconds(300)), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false))
        let query = start("sleep", in: session)
        try await eventually("it runs") { server.journal.contains("running sleep") }
        await session.close()
        #expect(server.journal.entries == ["opened", "running sleep", "stopped sleep", "closed"])
        #expect(await query.value == .cancelled)
    }

    @Test func aServerThatDoesNotAnswerIsLeftAlone() async throws {
        let server = RemoteServer(stopDelay: .seconds(60)), registry = registry(server, patience: .milliseconds(100)), start = ContinuousClock.now
        let session = try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false))
        let query = self.start("sleep", in: session)
        try await eventually("it runs") { server.journal.contains("running sleep") }
        await registry.closeAll()
        #expect(server.journal.entries == ["opened", "running sleep", "closed"] && ContinuousClock.now - start < .seconds(30))
        query.cancel()
    }

    /// The protocol answers by itself, and then an approval would be for any file at that path (APR-8).
    @Test func theMarkOfAFileGoesThrough() async throws {
        let config = ConnectionConfig(name: "Notes", engine: .sqlite, service: .file(SQLiteFile(path: "/notes.db")))
        #expect(try await registry(RemoteServer()).marked(config).service == .file(SQLiteFile(path: "/notes.db", mark: "of the server")))
    }

    @Test func everybodyWaitsForTheSameEnd() async throws {
        let server = RemoteServer(stopDelay: .milliseconds(200)), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(), purpose: .agent(readOnly: true))
        let query = start("sleep", in: session)
        try await eventually("it runs") { server.journal.contains("running sleep") }
        // The window closes it, and the app closes all of them at the same time.
        let first = Task { await session.close() }
        await registry.closeAll()
        #expect(server.journal.entries == ["opened", "running sleep", "stopped sleep", "closed"])
        await first.value
        _ = await query.value
    }

    @Test func closesAllAtTheSameTime() async throws {
        let server = RemoteServer(stopDelay: .milliseconds(500)), registry = registry(server), start = ContinuousClock.now
        var sessions: [any DatabaseSession] = []
        for number in 1...20 {
            let session = try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false))
            _ = self.start("sleep \(number)", in: session)
            try await eventually("it runs") { server.journal.contains("running sleep \(number)") }
            sessions.append(session)
        }
        await registry.closeAll()
        #expect(server.journal.entries.count { $0 == "closed" } == 20 && ContinuousClock.now - start < .seconds(9))
    }

    @Test func nothingStartsAfterTheEnd() async throws {
        let server = RemoteServer(), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false))
        await registry.closeAll()
        #expect(await start("SELECT 1", in: session).value == .cancelled)
        await #expect(throws: DBError.cancelled) { try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false)) }
        #expect(server.journal.entries == ["opened", "closed"])
    }

    @Test func oneThatOpensTooLateIsClosed() async throws {
        let server = RemoteServer(connectDelay: .milliseconds(200)), registry = registry(server)
        let opening = Task { try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false)) }
        try await Task.sleep(for: .milliseconds(50))
        await registry.closeAll()
        await #expect(throws: DBError.cancelled) { try await opening.value }
        #expect(server.journal.entries.isEmpty || server.journal.entries == ["opened", "closed"])
    }

    @Test func leavesEverythingElseToTheDriver() async throws {
        let server = RemoteServer(), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(), purpose: .agent(readOnly: true))
        #expect(session.engine == .postgres && session.purpose == .agent(readOnly: true))
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.commandTag == "OK")
        #expect(await session.currentDatabase == "shop")
        // Only the engines with keys answer about them.
        #expect(session as? any KeyValueSession == nil)
        let keys = try #require(try await registry.openSession(for: makeConnection(engine: .redis), purpose: .interactive(readOnly: false)) as? any KeyValueSession)
        try await keys.mutate(.delete(keys: []))
        #expect(server.journal.contains("mutated"))
    }

    /// They have an answer by default, so forgetting them would only show as “nobody checked it” and “cost unknown” (BQ-2, D14).
    @Test func whatTheDriverSaysOfItselfReachesTheApp() async throws {
        let server = RemoteServer(), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(engine: .mongodb), purpose: .agent(readOnly: true))
        #expect(await session.readOnlyGuarantee == .server(reason: "The stub refuses changes."))
        #expect(await session.chargesForReading)
        #expect(try await session.userAccess() == .readOnly)
        #expect(session as? any QueryEstimating == nil)
        let project = makeService(.bigQuery(BigQueryProject(project: "acme"))), warehouse = try await registry.openSession(for: project, purpose: .agent(readOnly: true))
        #expect(try await (warehouse as? any QueryEstimating)?.estimate("SELECT 1") == RemoteWarehouse.estimate)
        await registry.closeAll()
        await #expect(throws: DBError.cancelled) { try await (warehouse as? any QueryEstimating)?.estimate("SELECT 1") }
    }

    /// Closing one waits for the server too.
    @Test func onlySomeDriversDump() async throws {
        let server = RemoteServer(stopDelay: .milliseconds(200), holdsDumps: true), registry = registry(server)
        #expect(try await registry.openSession(for: makeConnection(), purpose: .agent(readOnly: true)) as? any DumpingSession == nil)
        let session = try #require(try await registry.openSession(for: makeConnection(engine: .mysql), purpose: .agent(readOnly: true)) as? any DumpingSession)
        let folder = try TemporaryFolder()
        let file = try FileDescriptor.open(folder.url.appending(path: "dump").path(percentEncoded: false), .writeOnly, options: .create, permissions: .ownerReadWrite)
        defer { try? file.close() }
        let dump = Task { try await session.dump(DumpRequest(format: .sql), to: DumpWriter(file), progress: { _ in }) }
        try await eventually("it runs") { server.journal.contains("running dump sleep") }
        await registry.closeAll()
        #expect(server.journal.entries.suffix(2) == ["stopped dump sleep", "closed"])
        await #expect(throws: DBError.cancelled) { try await dump.value }
    }

    /// Without this, every dump would say that the connection does not offer them.
    @Test func theRealDriversDumpAlsoThroughATunnel() {
        func dumps<Session: DatabaseSession>(_ driver: Session.Type) -> [Bool] {
            [TrackedSession<Session>.self as Any.Type, TrackedSession<TunneledSession<Session>>.self].map { $0 is any DumpingSession.Type }
        }
        #expect(dumps(PostgresSession.self) == [true, true] && dumps(MySQLSession.self) == [true, true])
        #expect(dumps(MongoSession.self) == [true, true] && dumps(RedisSession.self) == [true, true])
        #expect(dumps(MemcachedSession.self) == [false, false])
    }

    @Test func stoppingACallReachesTheDriver() async throws {
        let server = RemoteServer(), registry = registry(server)
        let session = try await registry.openSession(for: makeConnection(), purpose: .interactive(readOnly: false)), query = start("sleep", in: session)
        try await eventually("it runs") { server.journal.contains("running sleep") }
        query.cancel()
        #expect(await query.value == .cancelled)
        #expect(server.journal.entries == ["opened", "running sleep", "stopped sleep"])
    }
}
