import DBCore
import DBMemcached
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct SessionTests {
    private static let interactive = SessionPurpose.interactive(readOnly: false)

    // MARK: Connecting

    @Test func connectsAndReportsTheServer() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await session.serverInfo == ServerInfo(product: "Memcached", version: "1.6.21"))
        #expect(session.engine == .memcached && session.purpose == Self.interactive)
        #expect(await session.currentDatabase == nil)
        #expect(await session.isAlive)
        try await session.ping()
        await session.close()
        #expect(await !session.isAlive)
        #expect(await failure { try await session.run("get a") } == .connection("The session is closed."))
        #expect(await failure { try await session.ping() } == .connection("The session is closed."))
        #expect(fake.server.connectionCount == 1)
    }

    @Test(arguments: [
        ("HTTP/1.1 400 Bad Request\r\n", DBError.protocolViolation("The server does not answer like Memcached.")),
        ("CLIENT_ERROR unauthenticated\r\n", .authentication("This server asks for a user and password, which is not supported for Memcached.")),
        ("ERROR Too many open connections\r\n", .connection("The server refused the connection: Too many open connections")),
    ]) func explainsAFailedStart(greeting: String, expected: DBError) async throws {
        let server = try await LoopbackServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send(Data(greeting.utf8))
        }
        #expect(await failure { try await MemcachedSession.open(server.endpoint) } == expected)
    }

    @Test func acceptsProxiesWithoutVersion() async throws {
        let server = try await LoopbackServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send(Data("ERROR\r\n".utf8))
        }
        #expect(try await MemcachedSession.open(server.endpoint).serverInfo.version == "unknown")
    }

    @Test func givesUpOnASilentServer() async throws {
        let server = try await LoopbackServer { _, _ in }
        let start = ContinuousClock.now
        #expect(await failure { try await MemcachedSession.open(server.endpoint, timeout: .milliseconds(200)) }?.kind == "timeout")
        #expect(start.duration(to: .now) < .seconds(5))
    }

    /// CON-9
    @Test func errorsDoNotShowThePassword() async throws {
        let server = try await LoopbackServer { peer, _ in peer.close() }
        let config = ConnectionConfig(name: "test", engine: .memcached, hosts: [server.endpoint], username: "ana", password: "hunter2",
                                      tls: TLSConfig(mode: .disable))
        let error = try #require(await failure {
            try await MemcachedSession.connect(config: config, purpose: Self.interactive, endpoint: server.endpoint, tlsServerName: "db", connectTimeout: .seconds(5))
        })
        #expect(!String(reflecting: error).contains("hunter2"))
    }

    // MARK: TLS

    @Test func encryptsAndKeepsEncryptingAfterADrop() async throws {
        let server = try await LoopbackServer(identity: TestIdentity.make()) { peer, index in
            while case let data = try await peer.receive(), !data.isEmpty {
                if index == 0, data.starts(with: Data("get".utf8)) { return peer.close() }
                try await peer.send(Data(data.starts(with: Data("version".utf8)) ? "VERSION 1.6.21\r\n".utf8 : "END\r\n".utf8))
            }
        }
        let session = try await MemcachedSession.open(server.endpoint, tls: .prefer)
        #expect(await failure { try await session.run("get a") }?.kind == "outcomeUnknown")
        #expect(try await session.run("get a").rows == [])
        #expect(server.connectionCount == 2)
        #expect(await failure { try await MemcachedSession.open(server.endpoint, tls: .verifyFull) }?.kind == "tls")
    }

    /// memcached waits in silence for the end of the line when it gets a TLS handshake, which costs `prefer` 3 seconds.
    @Test func remembersThatTheServerHasNoTLS() async throws {
        let server = try await LoopbackServer { peer, _ in
            while case let data = try await peer.receive(), !data.isEmpty {
                guard data.first != 0x16 else { continue }
                try await peer.send(Data(data.starts(with: Data("version".utf8)) ? "VERSION 1.6.21\r\n".utf8 : "END\r\n".utf8))
            }
        }
        let session = try await MemcachedSession.open(server.endpoint, tls: .prefer)
        #expect(server.connectionCount == 2)
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(try await session.run("get a").rows == [])
        #expect(server.connectionCount == 3)
        #expect(await failure { try await MemcachedSession.open(server.endpoint, tls: .require, timeout: .milliseconds(300)) } != nil)
    }

    // MARK: Execution

    @Test func runsSeveralCommandsInOrder() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let results = try await session.execute("set a 3 0 \"one\"\n\nappend a 0 0 \" two\"\nget a\nget b", options: ExecuteOptions())
        #expect(results.map(\.commandTag) == ["STORED", "STORED", nil, nil])
        #expect(results.map(\.rows) == [[], [], [[.text("a"), .text("one two"), .int(3)]], []])
    }

    @Test func stopsAtTheFirstFailure() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.execute("set a 0 0 \"x\"\nincr a 1\nset b 0 0 \"y\"", options: ExecuteOptions()) }?.kind == "server")
        #expect(fake.item("a")?.value == Data("x".utf8) && fake.item("b") == nil)
        #expect(try await session.execute(" \n", options: ExecuteOptions()).isEmpty)
    }

    @Test func parsesEverythingBeforeRunningAnything() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.execute("set a 0 0 \"x\"\nbogus", options: ExecuteOptions()) }
            == .syntax(message: "Unknown command.", position: 14))
        #expect(fake.commands == [])
    }

    @Test func repliesGoToTheRightCaller() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<40 { fake.set("k\(number)", String(repeating: "v\(number)", count: 5_000)) }
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<40 {
                group.addTask { () async throws in
                    #expect(try await session.run("get k\(number)").rows.first?[1] == .text(String(repeating: "v\(number)", count: 5_000)))
                }
            }
            try await group.waitForAll()
        }
        #expect(fake.server.connectionCount == 1)
    }

    // MARK: Data blocks that a server could run as commands

    /// memcached 1.5 rejects this expiration, which does not fit in 32 bits, and then reads the value as the next command.
    @Test(arguments: ["1.5.22", "1.6.21"]) func neverSendsAValueThatTheServerWouldRun(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("precious", "data")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.run("set k 0 99999999999 \"flush_all\"") }?.kind == "unsupported")
        #expect(fake.item("precious") != nil)
        #expect(fake.commands == [])
    }

    /// `ms` took the length from a flag before 1.6.10 and does not exist before 1.6: the value would be left as a command.
    @Test(arguments: [("1.4.39", "ms k \"flush_all\""), ("1.6.9", "ms k \"flush_all\""), ("mcrouter 1.0", "ms k \"flush_all\""), ("1.5.22", "mg k v"), ("1.6", "mn")])
    func refusesMetaCommandsThatTheServerLacks(version: String, command: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("precious", "data")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.run(command) }?.kind == "unsupported")
        #expect(fake.item("precious") != nil)
        #expect(fake.commands == [])
    }

    @Test(arguments: ["1.6.10", "1.6.21_ubuntu", "1.10.0", "2.0.0"]) func runsMetaSetOnNewServers(version: String) async throws {
        let server = try await ScriptedServer(version: version, reply: "HD\r\n")
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(try await session.run("ms k \"flush_all\"").affectedRows == 1)
        #expect(server.received == "ms k 9\r\nflush_all\r\n")
    }

    // MARK: Row limit (ENG-5)

    @Test func cutsALongKeyListAndStaysUsable() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<30_000 { fake.set("key\(number)", "value") }
        for purpose in [Self.interactive, .agent(readOnly: true)] {
            let session = try await MemcachedSession.open(fake.server.endpoint, purpose: purpose)
            for _ in 0..<2 {
                let result = try await session.run("lru_crawler metadump all", limit: 10)
                #expect(result.rows.count == 10 && result.isTruncated)
                #expect(await session.isAlive)
            }
            #expect(try await session.run("get key7").rows.count == 1)
        }
    }

    @Test(arguments: [("get a b c", 2, true), ("get a b c", 3, false), ("get a b", 0, true), ("stats", 3, true), ("stats", 4, false),
                      ("lru_crawler metadump all", 3, false), ("lru_crawler metadump all", 0, true), ("mg a v", 0, true), ("mg a v", 1, false)])
    func marksOnlyResultsThatWereCut(command: String, limit: Int, isTruncated: Bool) async throws {
        let fake = try await FakeMemcached()
        for key in ["a", "b", "c"] { fake.set(key, "1") }
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let result = try await session.run(command, limit: limit)
        #expect(result.isTruncated == isTruncated)
        #expect(result.rows.count == limit)
        #expect(try await session.run("get a").rows.count == 1)
    }

    // MARK: Cancelling and timeouts (ENG-3)

    @Test func cancelStopsACommandAndTheSessionGoesOn() async throws {
        let fake = try await FakeMemcached(.init(ignores: { $0 == "get slow" }))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        async let slow = failure { try await session.run("get slow", timeout: nil) }
        try await eventually { fake.commands.contains("get slow") }
        async let queued = session.run("get a")
        await session.cancel()
        #expect(await slow == .cancelled)
        #expect(try await queued.rows == [])
        #expect(try await session.run("get a").rows == [])
        #expect(fake.server.connectionCount == 2)
        await session.cancel()
        #expect(try await session.run("get a").rows == [])
    }

    @Test func cancellingTheTaskIsTheSame() async throws {
        let fake = try await FakeMemcached(.init(ignores: { $0 == "get slow" }))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let slow = Task { await failure { try await session.run("get slow", timeout: nil) } }
        try await eventually { fake.commands.contains("get slow") }
        // One that waits for its turn is cancelled at once, and does not disturb the one that runs.
        let queued = Task { await failure { try await session.run("get queued", timeout: nil) } }
        // Long enough to be in the queue. If it is not there yet, the test still holds.
        try await Task.sleep(for: .milliseconds(50))
        queued.cancel()
        #expect(await queued.value == .cancelled)
        #expect(await session.isAlive)
        slow.cancel()
        #expect(await slow.value == .cancelled)
        #expect(try await session.run("get a").rows == [])
        #expect(!fake.commands.contains("get queued"))
    }

    @Test func timesOut() async throws {
        let fake = try await FakeMemcached(.init(ignores: { $0 == "get slow" }))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let start = ContinuousClock.now
        #expect(await failure { try await session.run("get slow", timeout: .milliseconds(100)) }?.kind == "timeout")
        #expect(start.duration(to: .now) < .seconds(5))
        #expect(try await session.run("get a").rows == [])
    }

    @Test func closeEndsARunningCommand() async throws {
        let fake = try await FakeMemcached(.init(ignores: { $0 == "get slow" }))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        async let slow = failure { try await session.run("get slow", timeout: nil) }
        try await eventually { fake.commands.contains("get slow") }
        async let queued = failure { try await session.run("get a", timeout: nil) }
        await session.close()
        #expect(await slow != nil)
        #expect(await queued == .connection("The session is closed."))
        #expect(fake.server.connectionCount == 1)
    }

    // MARK: Lost connections (ENG-4)

    @Test func doesNotRepeatACommandThatMayHaveRun() async throws {
        let server = try await ScriptedServer(reply: "", thenCloses: true)
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(await failure { try await session.run("incr a 1") }?.kind == "outcomeUnknown")
        #expect(server.received == "incr a 1\r\n")
        #expect(server.connectionCount == 1)
        #expect(await !session.isAlive)
    }

    @Test func aReplyCutInTheMiddleIsAnUnknownOutcome() async throws {
        let server = try await ScriptedServer(reply: "VALUE a 0 10\r\n123", thenCloses: true)
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(await failure { try await session.run("get a") }?.kind == "outcomeUnknown")
    }

    @Test func onlyInteractiveSessionsReconnect() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1")
        let interactive = try await MemcachedSession.open(fake.server.endpoint)
        let agent = try await MemcachedSession.open(fake.server.endpoint, purpose: .agent(readOnly: true))
        fake.server.dropConnections()
        try await eventually {
            let alive = await (interactive.isAlive, agent.isAlive)
            return !alive.0 && !alive.1
        }
        #expect(try await interactive.run("get a").rows.count == 1)
        #expect(await interactive.isAlive)
        #expect(await failure { try await agent.run("get a") } == .connection("The connection with the server was lost."))
        #expect(fake.server.connectionCount == 3)
    }

    // MARK: Tables

    @Test func hasNoTables() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let table = ObjectRef(name: "t")
        #expect(try await session.listDatabases() == [])
        #expect(try await session.listSchemas() == [])
        #expect(try await session.listObjects(schema: nil) == [])
        #expect(await failure { try await session.useDatabase("1") }?.kind == "unsupported")
        #expect(await failure { try await session.describe(table) }?.kind == "unsupported")
        #expect(await failure { try await session.browse(BrowseRequest(object: table)) }?.kind == "unsupported")
        #expect(await failure { try await session.count(table, filter: .none) }?.kind == "unsupported")
        #expect(await failure { try await session.preview(ChangeSet(object: table, columns: [], changes: [])) }?.kind == "unsupported")
        #expect(await failure { try await session.apply(ChangeSet(object: table, columns: [], changes: [])) }?.kind == "unsupported")
        #expect(fake.commands == [])
    }
}
