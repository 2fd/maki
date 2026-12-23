@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import System
import Testing

/// The test takes the place of `pg_dump`, whose process only waits: what matters here is what goes through the connection.
@Suite struct ToolBridgeTests {
    /// A dump in progress.
    private final class Stage {
        let server: FakePostgres
        let tools: FakeTools
        let session: PostgresSession
        let file: FileDescriptor
        let dump: Task<DumpReport, any Error>
        let process: pid_t

        init(_ settings: FakePostgres.Settings = .init(), answer: @escaping @Sendable (String) -> Reply = { _ in .command("OK") }) async throws {
            server = try await FakePostgres(settings) { $0.contains("relkind") ? FakeDumpCatalog.answer($0) : answer($0) }
            tools = try FakeTools()
            session = try await server.connect(tools: tools.tools)
            file = try tools.folder.file()
            dump = Task { [session, file] in try await session.dump(DumpRequest(format: .sql), to: DumpWriter(file)) { _ in } }
            process = try await tools.process()
        }

        deinit { try? file.close() }

        func connect() throws -> ToolClient { ToolClient(try tools.listener.connect(as: process)) }

        func logIn() async throws -> ToolClient {
            let client = try connect()
            try await client.start()
            return client
        }

        /// As `pg_dump` does when everything went well.
        func finish(_ client: ToolClient) async throws -> DumpReport {
            try await client.send("X")
            try tools.end("pg_dump", "echo dump; exit 0")
            return try await dump.value
        }

        func fail(_ client: ToolClient, _ script: String) async throws -> DBError? {
            client.socket.close()
            try tools.end("pg_dump", script)
            return await dbError { try await dump.value }
        }
    }

    private static func bytes(_ values: Int...) -> Data { values.reduce(Bytes()) { $0.int32($1) }.data }

    // MARK: Working

    @Test func theToolFindsAServerThatLetsItIn() async throws {
        let odd = FakeBackend.rowDescription([FakeColumn("ñ", 25)]) + FakeBackend.dataRow(["\u{1}\0Z", nil]) + Bytes.message("C", Bytes().string("SELECT 1"))
        let stage = try await Stage { $0 == "SELECT odd" ? .raw(odd) : .command("OK") }
        let client = try await stage.logIn()
        #expect(client.parameters == stage.server.settings.parameters)

        let start = client.received.count
        #expect(try await client.query("SELECT odd").map(\.type) == ["T", "D", "C", "Z"])
        #expect(client.received.dropFirst(start) == odd + Bytes.message("Z", Bytes().byte("I")))
        let report = try await stage.finish(client)
        #expect(report.bytes == 5)
        #expect(try stage.file.contents == Data("dump\n".utf8))

        // Its goodbye was not for the server, and the session goes on.
        #expect(stage.server.record.current.terminations == 0)
        #expect(stage.server.statements.suffix(2) == ["SELECT odd", "DISCARD ALL"])
        _ = try await stage.session.execute("SELECT 1", options: .init())
        #expect(stage.server.record.current.startups.count == 1)
    }

    @Test func theKeyOfTheServerIsASecret() async throws {
        let stage = try await Stage()
        let client = try await stage.logIn()
        #expect(client.key.count == 8)
        #expect(client.key.prefix(4) != Self.bytes(4001))
        #expect(!client.received.contains(Data([0xDE, 0xAD, 0xBE, 0xEF])))
        _ = try await stage.finish(client)
    }

    @Test func refusesEncryptionAndThenStarts() async throws {
        let stage = try await Stage()
        let client = try stage.connect()
        for code in [80_877_103, 80_877_104] {
            try await client.socket.write(Self.bytes(8, code))
            #expect(try await client.socket.read(exactly: 1) == Data("N".utf8))
        }
        try await client.start()
        _ = try await stage.finish(client)
    }

    @Test func offersTheProtocolThatTheServerSpeaks() async throws {
        let stage = try await Stage()
        let client = try stage.connect()
        try await client.socket.write(ToolClient.startup(version: 3 << 16 | 2, ["user": "database", "_pq_.new": "1"]))
        let messages = try await client.messages()
        #expect(messages.first == .init(type: "v", body: Self.bytes(3 << 16, 1) + Data("_pq_.new\0".utf8)))
        #expect(messages.dropFirst().first == .init(type: "R", body: Self.bytes(0)))
        _ = try await stage.finish(client)
    }

    @Test func worksWithMessagesInPieces() async throws {
        let stage = try await Stage { _ in .rows([FakeColumn("a", 25)], [["x"]]) }
        let client = try stage.connect()
        for byte in ToolClient.startup() { try await client.socket.write(Data([byte])) }
        _ = try await client.messages()
        for byte in Bytes.message("Q", Bytes().string("SELECT a")) + Bytes.message("S") { try await client.socket.write(Data([byte])) }
        #expect(try await client.messages().map(\.type) == ["T", "D", "C", "Z"])
        #expect(try await client.messages().map(\.type) == ["Z"])
        _ = try await stage.finish(client)
        #expect(stage.server.statements.contains("SELECT a"))
    }

    /// Whatever the server had already said is for the tool.
    @Test func passesWhatNobodyHadRead() async throws {
        let server = try await FakePostgres(), tools = try FakeTools(), folder = tools.folder
        let stream = try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "")
        try await stream.write(ToolClient.startup())
        var greeting = Data()
        while greeting.suffix(6) != Bytes.message("Z", Bytes().byte("I")) { greeting += try await stream.read(upTo: 1 << 16) }

        let notice = Bytes.message("N", FakeBackend.report(["S": "NOTICE", "M": "hello"]))
        let link = PostgresToolBridge.Link(stream: stream, parameters: ["a": "b"], unread: notice) {}
        let bridge = PostgresToolBridge(listener: tools.listener, link: link, rules: nil)
        let tool = try ToolProcess("\(folder.path)/bin/pg_dump", [])
        let ending = Task { await bridge.attend(tool) }
        let client = ToolClient(try tools.listener.connect(as: tool.processID))
        try await client.start()
        #expect(client.parameters == ["a": "b"])
        #expect(try await client.messages(until: "N").last?.body == Data(notice.dropFirst(5)))
        try await client.send("X")
        try tools.end()
        #expect(await ending.value.isInStep)
    }

    /// The change of the tool stays in the session until it undoes it.
    @Test func noticesTheSettingsThatTheToolChanged() async throws {
        let stage = try await Stage()
        let client = try await stage.logIn()
        #expect(try await client.query("SET client_encoding TO 'LATIN1'").map(\.type) == ["S", "C", "Z"])
        _ = try await stage.finish(client)
        _ = try await stage.session.execute("SELECT 1", options: .init())
        #expect(stage.server.statements.suffix(3) == ["DISCARD ALL", "SET client_encoding TO 'UTF8'", "SELECT 1"])
    }

    @Test func leavesTheTransactionOfTheTool() async throws {
        let stage = try await Stage()
        let client = try await stage.logIn()
        _ = try await client.query("BEGIN")
        _ = try await stage.finish(client)
        #expect(stage.server.statements.suffix(3) == ["BEGIN", "ROLLBACK", "DISCARD ALL"])
    }

    // MARK: Strangers

    @Test func attendsOnlyTheProcessThatItLaunched() async throws {
        let stage = try await Stage()
        for process in [1, nil, getpid(), stage.process + 1] {
            let stranger = ToolClient(try stage.tools.listener.connect(as: process))
            try? await stranger.socket.write(ToolClient.startup())
            #expect(await stranger.isClosed)
        }
        _ = try await stage.finish(try await stage.logIn())
        #expect(throws: TestFailure.self) { try stage.connect() }
    }

    @Test func hasOneConnectionThatWorksAndAFewToCancel() async throws {
        let stage = try await Stage()
        let client = try await stage.logIn()
        for _ in 0..<7 {
            let other = try stage.connect()
            try await other.socket.write(ToolClient.startup())
            #expect(try await other.messages(until: "E").first?.text.contains("only one connection") == true)
            #expect(await other.isClosed)
        }
        let last = try stage.connect()
        try? await last.socket.write(ToolClient.startup())
        #expect(await last.isClosed)
        _ = try await client.query("SELECT 1")
        _ = try await stage.finish(client)
    }

    @Test(arguments: [bytes(7, 196_608), bytes(-1, 196_608), bytes(20_000, 196_608), bytes(.max, 80_877_102)])
    func hangsUpOnABrokenStart(start: Data) async throws {
        let stage = try await Stage()
        let client = try stage.connect()
        try await client.socket.write(start)
        #expect(await client.isClosed)
        _ = try await stage.finish(try await stage.logIn())
    }

    @Test func doesNotSpeakTheOldProtocol() async throws {
        let stage = try await Stage()
        let client = try stage.connect()
        try await client.socket.write(ToolClient.startup(version: 2 << 16))
        #expect(try await client.messages(until: "E").first?.text.contains("not supported") == true)
        _ = try await stage.finish(try await stage.logIn())
    }

    @Test func stopsAToolThatBreaksTheProtocol() async throws {
        let stage = try await Stage()
        let client = try await stage.logIn()
        try await client.socket.write(Data("Q".utf8) + Self.bytes(3))
        #expect(try await client.messages(until: "E").first?.text.contains("malformed") == true)
        #expect(try await stage.fail(client, "exit 1") != nil)
        #expect(!stage.server.statements.contains { $0.contains("malformed") })
    }

    // MARK: Cancelling

    @Test func aCancelOfTheToolReachesTheServer() async throws {
        let stage = try await Stage { $0.contains("slow") ? .working : .command("OK") }
        let client = try await stage.logIn()
        try await client.send("Q", Bytes().string("SELECT slow"))
        try await stage.server.eventually("the statement runs") { $0.statements.last == "SELECT slow" }

        let liar = try stage.connect()
        try await liar.socket.write(ToolClient.cancel(client.key.prefix(4) + Data([1, 2, 3, 4])))
        #expect(await liar.isClosed)
        #expect(stage.server.record.current.cancelRequests.isEmpty)

        let helper = try stage.connect()
        try await helper.socket.write(ToolClient.cancel(client.key))
        #expect(try await client.messages().map(\.type) == ["E", "Z"])
        let request = try #require(stage.server.record.current.cancelRequests.first)
        #expect(request.processID == 4001)
        #expect(request.secret == Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // Now there is nothing to cancel, and the request could hit what comes next.
        let late = try stage.connect()
        try await late.socket.write(ToolClient.cancel(client.key))
        #expect(await late.isClosed)
        #expect(stage.server.record.current.cancelRequests.count == 1)
        _ = try await stage.finish(client)
    }

    @Test func cancellingStopsTheToolAndTheServer() async throws {
        let stage = try await Stage { $0.contains("slow") ? .working : .command("OK") }
        let client = try await stage.logIn()
        try await client.send("Q", Bytes().string("SELECT slow"))
        try await stage.server.eventually("the statement runs") { $0.statements.last == "SELECT slow" }
        stage.dump.cancel()
        // It does not close its connection, as if it had been killed without time for anything.
        #expect(await dbError { try await stage.dump.value } == .cancelled)
        #expect(kill(stage.process, 0) == -1)
        #expect(!stage.server.record.current.cancelRequests.isEmpty)
        withExtendedLifetime(client) {}
    }

    @Test func closingTheSessionStopsTheTool() async throws {
        let stage = try await Stage()
        _ = try await stage.logIn()
        await stage.session.close()
        #expect(await dbError { try await stage.dump.value } != nil)
        #expect(kill(stage.process, 0) == -1)
    }

    // MARK: Failures

    @Test func aToolThatLeavesHalfwayStopsTheServer() async throws {
        let stage = try await Stage { $0.contains("slow") ? .working : .command("OK") }
        let client = try await stage.logIn()
        try await client.send("Q", Bytes().string("SELECT slow"))
        try await stage.server.eventually("the statement runs") { $0.statements.last == "SELECT slow" }
        let error = try await stage.fail(client, "echo partial; exit 3")
        #expect(!stage.server.record.current.cancelRequests.isEmpty)
        #expect(error?.serverError?.message.contains("canceling statement") == true)
    }

    @Test(arguments: [("exit 3", "pg_dump ended with status 3 and gave no reason."), ("kill -9 $$", "pg_dump was stopped by the signal 9 and gave no reason.")])
    func aToolThatDiesIsAnError(script: String, message: String) async throws {
        let stage = try await Stage()
        #expect(try await stage.fail(try await stage.logIn(), "echo partial; \(script)")?.serverError?.message == message)
    }

    @Test func aToolThatNeverConnectsIsAnErrorToo() async throws {
        let stage = try await Stage()
        try stage.tools.end("pg_dump", "echo 'pg_dump: error: could not connect' >&2; exit 1")
        #expect(await dbError { try await stage.dump.value }?.serverError?.message == "pg_dump failed: could not connect.")
        // Nobody touched the connection.
        _ = try await stage.session.execute("SELECT 1", options: .init())
        #expect(stage.server.record.current.startups.count == 1)
    }

    @Test func tellsWhenTheConnectionDrops() async throws {
        let stage = try await Stage { $0.contains("break") ? .hangUp : .command("OK") }
        let client = try await stage.logIn()
        try await client.send("Q", Bytes().string("SELECT break"))
        #expect(await client.isClosed)
        let error = try await stage.fail(client, "echo 'pg_dump: error: query failed: server closed the connection unexpectedly' >&2; exit 1")
        #expect(error?.isConnection == true)
    }

    // MARK: Memory

    @Test func aToolThatReadsSlowlySlowsTheServerDown() async throws {
        let stage = try await Stage { $0.contains("endless") ? .endlessRows([FakeColumn("a", 25)], [String(repeating: "x", count: 100)]) : .command("OK") }
        let client = try await stage.logIn()
        try await client.send("Q", Bytes().string("SELECT endless"))
        var batches = -1
        while case let now = stage.server.record.current.batches, now != batches || now == 0 {
            batches = now
            try await Task.sleep(for: .milliseconds(200))
        }
        // Of half a megabyte each: what fits between the two programs, and nothing else.
        #expect(batches < 40)
        _ = try await client.socket.read(exactly: 16 << 20)
        try await stage.server.eventually("the server goes on") { [batches] in $0.batches > batches }
        stage.dump.cancel()
        #expect(await dbError { try await stage.dump.value } == .cancelled)
    }
}
