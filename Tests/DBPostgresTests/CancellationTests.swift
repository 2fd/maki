import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct CancellationTests {
    private static func answer(_ text: String) -> Reply {
        text.contains("slow") ? .working : .rows([FakeColumn("n", OID.int4)], [["1"]])
    }
    static let purposes: [SessionPurpose] = [.interactive(readOnly: false), .interactive(readOnly: true), .agent(readOnly: true)]

    private func start(_ session: PostgresSession, on server: FakePostgres, _ options: ExecuteOptions = .init()) async throws -> Task<[ResultSet], any Error> {
        let running = Task { try await session.execute("SELECT slow FROM t", options: options) }
        try await server.eventually("the statement runs") { $0.statements.contains { $0.contains("slow") } }
        return running
    }

    @Test(arguments: purposes) func cancelStopsTheStatementOnTheServer(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect(purpose)
        let running = try await start(session, on: server)
        await session.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        let request = server.record.current.cancelRequests.first
        #expect(request?.processID == 4001)
        #expect(request?.secret == Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
        if purpose.isReadOnly { #expect(server.statements.suffix(2) == ["P:SELECT 1", "ROLLBACK"]) }
    }

    @Test(arguments: purposes) func cancellingTheTaskDoesTheSame(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect(purpose)
        let running = try await start(session, on: server)
        running.cancel()
        #expect(await dbError { try await running.value } == .cancelled)
        #expect(server.record.current.cancelRequests.count >= 1)
        #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
    }

    @Test(arguments: purposes) func stopsWhenTheTimeIsUp(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect(purpose)
        let error = await dbError { try await session.execute("SELECT slow FROM t", options: .init(timeout: .milliseconds(100))) }
        #expect(error == .timeout("The server did not finish in 100 ms."))
        #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
    }

    @Test func aCancelAfterTheEndDoesNotTouchTheNextStatement() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect()
        _ = try await session.execute("SELECT 1", options: .init())
        await session.cancel()
        #expect(try await session.execute("SELECT 1", options: .init()).count == 1)
        #expect(server.record.current.cancelRequests.isEmpty)
    }

    /// The first statement ends by itself while the request is on its way. The server applies a request to whatever it runs.
    @Test func aLateRequestDoesNotHitTheNextStatement() async throws {
        var settings = FakePostgres.Settings()
        // The first number has to leave time for `cancel` on a busy Mac.
        settings.cancelDelay = .milliseconds(1_200)
        let server = try await FakePostgres(settings) { .commandAfter(.milliseconds($0.contains("first") ? 800 : 1_000), tag: "UPDATE 1") }
        let session = try await server.connect()
        let running = Task { try await session.execute("UPDATE first SET n = 1", options: .init()) }
        try await server.eventually("the statement runs") { $0.statements.contains { $0.contains("first") } }
        await session.cancel()
        // It did run, so saying “cancelled” would be wrong.
        #expect(try await running.value.first?.affectedRows == 1)
        #expect(server.record.current.cancelRequests.count == 1)
        #expect(try await session.execute("UPDATE second SET n = 1", options: .init()).first?.affectedRows == 1)
    }

    @Test func dropsTheCallsThatWait() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect()
        let first = try await start(session, on: server)
        let second = Task { try await session.execute("DELETE FROM t", options: .init()) }
        try await Task.sleep(for: .milliseconds(50))
        await session.cancel()
        #expect(await dbError { try await first.value } == .cancelled)
        #expect(await dbError { try await second.value } == .cancelled)
        #expect(!server.statements.contains("DELETE FROM t"))
    }

    @Test func cancellingAWaitingTaskLeavesTheRunningOneAlone() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect()
        let first = try await start(session, on: server)
        let second = Task { try await session.execute("DELETE FROM t", options: .init()) }
        try await Task.sleep(for: .milliseconds(20))
        second.cancel()
        #expect(await dbError { try await second.value } == .cancelled)
        #expect(server.record.current.cancelRequests.isEmpty)
        await session.cancel()
        _ = await first.result
    }

    /// The session never has to wait for these rows, so it must make room for the cancellation by itself. The text calls a function,
    /// so the session does not stop at the row limit.
    @Test(arguments: [nil, .milliseconds(200)] as [Duration?]) func stopsAServerThatSendsFasterThanItReads(timeout: Duration?) async throws {
        let server = try await FakePostgres { $0.contains("flood") ? .endlessRows([FakeColumn("n", OID.int4)], ["9"]) : Self.answer($0) }
        let session = try await server.connect()
        // Without it, a failure of this test would never end.
        let rescue = Task {
            try await Task.sleep(for: .seconds(15))
            server.dropConnections()
        }
        defer { rescue.cancel() }
        let running = Task { try await session.execute("SELECT flood(n) FROM t", options: .init(rowLimit: 10, timeout: timeout)) }
        try await server.eventually("the statement runs") { $0.statements.contains { $0.contains("flood") } }
        if timeout == nil {
            try await Task.sleep(for: .milliseconds(200))
            await session.cancel()
        }
        #expect(await dbError { try await running.value } == (timeout == nil ? .cancelled : .timeout("The server did not finish in 200 ms.")))
        #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
    }

    /// An error of the server that has nothing to do with the cancellation is not hidden behind it.
    @Test func aStatementTimeoutOfTheServerIsItsError() async throws {
        let server = try await FakePostgres { _ in .error(code: "57014", message: "canceling statement due to statement timeout") }
        let session = try await server.connect()
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.serverError?.code == "57014")
    }

    @Test func runsCallsInOrder() async throws {
        let server = try await FakePostgres { .rows([FakeColumn("t", OID.text)], [[$0]]) }
        let session = try await server.connect()
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for number in 0..<40 {
                group.addTask {
                    let text = "SELECT \(number)"
                    return try await session.execute(text, options: .init()).first?.rows == [[.text(text)]]
                }
            }
            for try await isRight in group { #expect(isRight) }
        }
    }

    /// Without a key there is no way to cancel, and waiting could take forever.
    @Test func leavesWhenTheServerGaveNoKey() async throws {
        let server = try await FakePostgres(.init(secret: nil), answer: Self.answer)
        let session = try await server.connect()
        let running = try await start(session, on: server)
        await session.cancel()
        #expect(await dbError { try await running.value }?.isOutcomeUnknown == true)
        #expect(await !session.isAlive)
    }

    /// Takes the ten seconds that a server has to react.
    @Test func givesUpOnAServerThatIgnoresIt() async throws {
        var settings = FakePostgres.Settings()
        settings.ignoresCancelRequests = true
        let server = try await FakePostgres(settings, answer: Self.answer)
        let session = try await server.connect()
        let running = try await start(session, on: server)
        await session.cancel()
        #expect(await dbError { try await running.value }?.isOutcomeUnknown == true)
        #expect(server.record.current.cancelRequests.count > 3)
        #expect(await !session.isAlive)
    }

    @Test func closingStopsEverything() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect()
        let running = try await start(session, on: server)
        await session.close()
        #expect(await dbError { try await running.value }?.isOutcomeUnknown == true)
        #expect(await dbError { try await session.execute("SELECT 1", options: .init()) }?.isConnection == true)
        try await server.eventually("the statement is cancelled") { $0.cancelRequests.count == 1 }
    }
}
