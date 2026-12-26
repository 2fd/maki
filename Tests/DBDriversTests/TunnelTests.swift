import DBCore
import DBNet
import Foundation
import Synchronization
import Testing
@testable import DBDrivers

@Suite(.timeLimit(.minutes(1))) struct TunnelTests {
    private let interactive = SessionPurpose.interactive(readOnly: false)
    private let config = makeConfig(.postgres, at: hidden, ssh: "bastion")

    // MARK: Lifetime

    @Test func sessionsShareOneTunnelUntilTheLastOneCloses() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory()
        // At the same time, so that all of them need a tunnel that is still opening.
        try ssh.delay(seconds: 0.2)
        async let one = factory.openSession(for: config, purpose: interactive)
        async let two = factory.openSession(for: config, purpose: .agent(readOnly: false))
        let sessions = [try await one, try await two, try await factory.openSession(for: config, purpose: interactive)]
        #expect(try ssh.launches.count == 1)

        await sessions[0].close()
        await sessions[1].close()
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await sessions[2].value(of: "SELECT 1") == "1")
        #expect(try ssh.running.count == 1)

        await sessions[2].close()
        try await waitUntil { try ssh.running.isEmpty }
        #expect(try ssh.launches.count == 1)
    }

    @Test func otherServersAndOtherSSHHostsHaveTheirOwnTunnel() async throws {
        let server = try await FakePostgres(), other = HostPort(host: "replica.internal", port: 7001)
        let ssh = try FakeSSH(routes: [hidden.description: server.port, other.description: server.port]), factory = ssh.factory()
        let configs = [config, makeConfig(.postgres, at: other, ssh: "bastion"), makeConfig(.postgres, at: hidden, ssh: "gateway")]
        var sessions: [any DatabaseSession] = []
        for config in configs { sessions.append(try await factory.openSession(for: config, purpose: interactive)) }
        #expect(try ssh.running.map { "\($0.sshHost) \($0.server)" }
            == ["bastion \(hidden)", "bastion \(other)", "gateway \(hidden)"])
        for session in sessions { await session.close() }
    }

    @Test func aSessionThatNobodyClosedDoesNotLeaveSSHRunning() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        var session: (any DatabaseSession)? = try await ssh.factory(linger: .seconds(60)).openSession(for: config, purpose: interactive)
        #expect(await session?.isAlive == true)
        session = nil
        try await waitUntil { try ssh.running.isEmpty }
    }

    @Test func quittingStopsEverySSH() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory(linger: .seconds(60))
        let session = try await factory.openSession(for: config, purpose: interactive)
        let closed = try await factory.openSession(for: makeConfig(.postgres, at: hidden, ssh: "gateway"), purpose: interactive)
        await closed.close()
        #expect(try ssh.running.count == 2)
        factory.closeTunnels()
        try await waitUntil { try ssh.running.isEmpty }
        #expect(await !session.isAlive)
    }

    /// New sessions avoid a tunnel that did not work for one of them, but the older ones still use it.
    @Test func quittingStopsTheTunnelsThatAreNotSharedAnyMore() async throws {
        let connections = Mutex(0)
        let server = try await FakeListener { peer in
            let number = connections.withLock { $0 += 1; return $0 }
            while case let line = try await peer.readLine() { if number != 2 { peer.send(line == "version" ? "VERSION 1.6.21\r\n" : "END\r\n") } }
        }
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory(timeout: .seconds(3))
        let config = makeConfig(.memcached, at: hidden, ssh: "bastion")
        let old = try await factory.openSession(for: config, purpose: interactive)
        guard case .timeout = try await failure({ try await factory.openSession(for: config, purpose: interactive) }) else { return #expect(Bool(false)) }
        let new = try await factory.openSession(for: config, purpose: interactive)
        try await old.ping()
        try await new.ping()
        #expect(try ssh.running.count == 2)
        factory.closeTunnels()
        try await waitUntil { try ssh.running.isEmpty }
        #expect(await !old.isAlive)
    }

    @Test func quittingAlsoStopsAnSSHThatIsStillConnecting() async throws {
        let ssh = try FakeSSH(routes: [:]), factory = ssh.factory()
        try ssh.delay(seconds: 30)
        let opening = Task { [config, interactive] in try await factory.openSession(for: config, purpose: interactive) }
        try await waitUntil { try ssh.launches.count == 1 }
        factory.closeTunnels()
        #expect(try await failure { try await opening.value } == .cancelled)
        try await waitUntil { try ssh.running.isEmpty }
    }

    /// The drivers cancel from a connection of their own, which needs the tunnel too, even after the session closed.
    @Test func cancelRequestsGoThroughTheTunnel() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory(linger: .seconds(2))
        let session = try await factory.openSession(for: config, purpose: interactive)
        let cancelled = Task { try await session.value(of: FakePostgres.endless) }
        try await waitUntil { server.queries.count == 1 }
        await session.cancel()
        #expect(try await failure { try await cancelled.value } == .cancelled)
        #expect(server.cancelCount == 1)
        #expect(try await session.value(of: "SELECT 1") == "1")

        let abandoned = Task { try await session.value(of: FakePostgres.endless) }
        try await waitUntil { server.queries.count == 3 }
        await session.close()
        try await waitUntil { server.cancelCount == 2 }
        _ = try await failure { try await abandoned.value }
        try await waitUntil { try ssh.running.isEmpty }
        #expect(try ssh.launches.count == 1)
    }

    // MARK: Opening

    @Test func cancellingStopsSSHUnlessSomebodyElseNeedsIt() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory()
        try ssh.delay(seconds: 1.5)
        let first = Task { [config, interactive] in try await factory.openSession(for: config, purpose: interactive) }
        let second = Task { [config, interactive] in try await factory.openSession(for: config, purpose: interactive) }
        try await waitUntil { try ssh.launches.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        first.cancel()
        #expect(try await failure { try await first.value } == .cancelled)
        #expect(started.duration(to: .now) < .seconds(1))
        let session = try await second.value
        #expect(await session.isAlive)
        #expect(try ssh.launches.count == 1)
        await session.close()
        try await waitUntil { try ssh.running.isEmpty }

        let alone = Task { [config, interactive] in try await factory.openSession(for: config, purpose: interactive) }
        try await waitUntil { try ssh.launches.count == 2 }
        alone.cancel()
        #expect(try await failure { try await alone.value } == .cancelled)
        try await waitUntil { try ssh.running.isEmpty }
        // The attempt that was given up does not spoil the next one.
        #expect(await (try factory.openSession(for: config, purpose: interactive)).isAlive)
    }

    @Test func reportsWhatSSHSaid() async throws {
        let ssh = try FakeSSH(routes: [:])
        try ssh.fail(with: "me@bastion: Permission denied (publickey).\n")
        #expect(try await failure { try await ssh.factory().openSession(for: config, purpose: interactive) }
            == .tunnel("The SSH tunnel through “bastion” failed: me@bastion: Permission denied (publickey)."))
    }

    @Test(arguments: Engine.allCases.filter(\.hasServers), [TLSMode.disable, .require])
    func explainsThatTheSSHHostCannotReachTheServer(engine: Engine, tls: TLSMode) async throws {
        let ssh = try FakeSSH(routes: [:])
        #expect(try await failure { try await ssh.factory().openSession(for: makeConfig(engine, at: hidden, tls: tls, ssh: "bastion"), purpose: interactive) }
            == .tunnel("The SSH tunnel through “bastion” works, but the connection to db.internal:7000 is closed at once. "
                + "Check the host and the port, and that “bastion” can reach them."))
    }

    @Test func explainsItForEveryMemberOfAReplicaSet() async throws {
        let ssh = try FakeSSH(routes: [:])
        var config = makeConfig(.mongodb, at: hidden, ssh: "bastion")
        config.hosts.append(HostPort(host: "db2.internal", port: 7000))
        #expect(try await failure { try await ssh.factory().openSession(for: config, purpose: interactive) }.localizedDescription
            .contains("the connection to db.internal:7000, db2.internal:7000 is closed at once"))

        // One that answers makes it a problem of the replica set.
        let secondary = try await FakeMongo()
        secondary.member = .init(set: "rs0", isPrimary: false, hosts: config.hosts.map(\.description), primary: "db2.internal:7000")
        let other = try FakeSSH(routes: [hidden.description: secondary.listener.port])
        #expect(try await failure { try await other.factory().openSession(for: config, purpose: interactive) }.localizedDescription
            .hasPrefix("The replica set “rs0” has no primary that can be reached. Its primary is db2.internal:7000"))
    }

    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func aSilentServerIsNamedByItsAddress(engine: Engine) async throws {
        let server = try await FakeListener { peer in while true { _ = try await peer.readSome() } }
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let error = try await failure {
            try await ssh.factory(timeout: .seconds(3), tunnelTimeout: .seconds(5)).openSession(for: makeConfig(engine, at: hidden, ssh: "bastion"), purpose: interactive)
        }
        guard case .timeout(let message) = error else { return #expect(error == .timeout("")) }
        #expect(message.contains("db.internal:7000"))
        #expect(message.hasSuffix("“bastion” may not be able to reach it."))
        #expect(!message.contains("127.0.0.1"))
    }

    @Test func saysThatTheTunnelDroppedDuringTheLogin() async throws {
        let (arrivals, continuation) = AsyncStream.makeStream(of: Void.self)
        let server = try await FakeListener { peer in
            while true {
                _ = try await peer.readSome()
                continuation.yield()
            }
        }
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let opening = Task { [config, interactive] in try await ssh.factory().openSession(for: config, purpose: interactive) }
        _ = await arrivals.first { _ in true }
        try await ssh.drop()
        #expect(try await failure { try await opening.value } == .tunnel("The SSH tunnel through “bastion” dropped while connecting."))
    }

    @Test func aRejectedPasswordIsNotATunnelProblem() async throws {
        let server = try await FakePostgres(password: "right")
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory(linger: .seconds(5))
        var config = makeConfig(.postgres, at: hidden, ssh: "bastion", password: "wr0ng-s3cret")
        #expect(try await failure { try await factory.openSession(for: config, purpose: interactive) }
            == .authentication("password authentication failed for user \"app\""))
        // Correcting it does not bother the user with another SSH login.
        config.password = "right"
        #expect(await (try factory.openSession(for: config, purpose: interactive)).isAlive)
        #expect(try ssh.launches.count == 1)
    }

    /// The driver of an agent must not come back through another tunnel, in the middle of a restore for example.
    @Test func anAgentOnlyHasTheTunnelsOfItsFirstConnection() async throws {
        let server = try await FakePostgres(), other = HostPort(host: "replica.internal", port: 7001)
        let ssh = try FakeSSH(routes: [hidden.description: server.port, other.description: server.port])
        let passage = TunnelPassage(ssh: SSHConfig(host: "bastion"), pool: TunnelPool(executable: ssh.executable, lingerTime: .milliseconds(100)))
        let first = try await passage.tunnel(to: hidden)
        passage.settle(on: hidden, staysOpen: false)
        #expect(try await passage.tunnel(to: hidden) === first)
        #expect(try await failure { try await passage.tunnel(to: other) } == .connection("The SSH tunnel dropped."))
        try await ssh.drop()
        try await waitUntil { !first.isOpen }
        #expect(try await failure { try await passage.tunnel(to: hidden) } == .connection("The SSH tunnel dropped."))
        passage.close()
        #expect(try await failure { try await passage.tunnel(to: hidden) } == .connection("The session is closed."))
        #expect(try ssh.launches.count == 1)
    }

    // MARK: Losing the tunnel

    @Test func anInteractiveSessionOpensAnotherTunnel() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: makeConfig(.postgres, at: hidden, ssh: "bastion", database: "shop"), purpose: interactive)
        try await session.useDatabase("archive")
        try await ssh.drop()
        #expect(await !session.isAlive)
        // Looking does not reconnect.
        #expect(try await failure { try await session.ping() } == .connection("The SSH tunnel dropped."))
        #expect(try ssh.launches.count == 1)

        // Calls that come together share the new tunnel.
        async let first = session.execute("SELECT 1", options: ExecuteOptions())
        async let second = session.execute("SELECT 2", options: ExecuteOptions())
        let results = try await first + second
        #expect(results.map(\.rows.count) == [1, 1])
        #expect(results.flatMap(\.notices) == ["The SSH tunnel had dropped and was opened again. Session settings and temporary tables were lost."])
        #expect(try ssh.launches.count == 2)
        #expect(await session.isAlive)
        #expect(await session.currentDatabase == "archive")
        #expect(server.databases.last == "archive")
        #expect(server.queries.sorted() == ["SELECT 1", "SELECT 2"])
        await session.close()
        try await waitUntil { try ssh.running.isEmpty }
    }

    @Test func anAgentSessionDoesNot() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: .agent(readOnly: false))
        try await ssh.drop(under: session)
        #expect(try await failure { try await session.value(of: "SELECT 1") } == .connection("The SSH tunnel dropped."))
        #expect(server.queries.isEmpty)
        #expect(try ssh.launches.count == 1)
    }

    /// Alone, the statement would be committed at once and could not be rolled back.
    @Test func aStatementOfALostTransactionDoesNotRun() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        _ = try await session.execute("BEGIN", options: ExecuteOptions())
        try await ssh.drop(under: session)
        // Another panel may reconnect first.
        _ = try await session.listSchemas()
        let before = server.queries.count
        let error = try await failure { try await session.value(of: "SELECT 'delete'") }
        guard case .connection(let message) = error else { return #expect(error == .connection("")) }
        #expect(message.contains("rolled back any open transaction"))
        #expect(server.queries.count == before)
        #expect(try await session.value(of: "SELECT 'delete'") == "1")
    }

    @Test func cancellingWhileTheTunnelReopens() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        try await ssh.drop(under: session)
        try ssh.delay(seconds: 5)
        let waiting = Task { try await session.value(of: "SELECT 1") }
        try await waitUntil { try ssh.launches.count == 2 }
        await session.cancel()
        #expect(try await failure { try await waiting.value } == .cancelled)
        try await waitUntil { try ssh.running.isEmpty }
        #expect(server.queries.isEmpty)

        try ssh.delay(seconds: 0)
        #expect(try await session.value(of: "SELECT 1") == "1")
    }

    @Test func aFailureToReopenIsReportedAndDoesNotEndTheSession() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        try await ssh.drop(under: session)
        try ssh.fail(with: "ssh: connect to host bastion port 22: Network is unreachable\n")
        #expect(try await failure { try await session.value(of: "SELECT 1") }
            == .tunnel("The SSH tunnel through “bastion” failed: ssh: connect to host bastion port 22: Network is unreachable"))
        try ssh.fail(with: "")
        #expect(try await session.value(of: "SELECT 1") == "1")
    }

    @Test func closingWhileTheTunnelReopensLeavesNothingBehind() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        try await ssh.drop(under: session)
        try ssh.delay(seconds: 30)
        let waiting = Task { try await session.value(of: "SELECT 1") }
        try await waitUntil { try ssh.launches.count == 2 }
        let started = ContinuousClock.now
        await session.close()
        _ = try await failure { try await waiting.value }
        #expect(started.duration(to: .now) < .seconds(5))
        try await waitUntil { try ssh.running.isEmpty }
        #expect(try await failure { try await session.value(of: "SELECT 1") } == .connection("The session is closed."))
        #expect(server.queries.isEmpty)
    }

    /// After the Mac slept, `ssh` needs a while to notice that its connection is dead.
    @Test func aTunnelThatStoppedMovingIsReplaced() async throws {
        let server = try await FakeServers.redis()
        let ssh = try FakeSSH(routes: [hidden.description: server.port]), factory = ssh.factory(timeout: .seconds(3))
        let config = makeConfig(.redis, at: hidden, ssh: "bastion")
        let session = try await factory.openSession(for: config, purpose: interactive)
        try await session.useDatabase("3")
        try ssh.freeze()
        #expect(try await failure { try await session.execute("GET a", options: ExecuteOptions(timeout: .milliseconds(300))) } != .cancelled)
        #expect(try await session.value(of: "GET a") == "3:a")
        #expect(try ssh.launches.count == 2)

        // The same for a new session that gets a tunnel that is already open.
        try ssh.freeze()
        #expect(try await failure { try await factory.openSession(for: config, purpose: interactive) } != .cancelled)
        #expect(try await factory.openSession(for: config, purpose: interactive).value(of: "GET b") == "0:b")
        #expect(try ssh.launches.count == 3)
    }

    /// The driver connects again by itself while the tunnel works, and only knows the local end.
    @Test func errorsOfAnOpenSessionNameTheServer() async throws {
        let connections = Mutex(0)
        let server = try await FakeListener { peer in
            let isFirst = connections.withLock { $0 += 1; return $0 == 1 }
            while case let line = try await peer.readLine() {
                guard line == "version" else { return }
                if isFirst { peer.send("VERSION 1.6.21\r\n") }
            }
        }
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory(timeout: .seconds(3)).openSession(for: makeConfig(.memcached, at: hidden, ssh: "bastion"), purpose: interactive)
        guard case .outcomeUnknown = try await failure({ try await session.value(of: "get a") }) else { return #expect(Bool(false)) }
        #expect(try await failure { try await session.value(of: "get a") } == .timeout("db.internal:7000 accepted the connection but did not answer."))
        #expect(try ssh.launches.count == 1)
    }

    @Test func aSlowQueryDoesNotCostTheTunnel() async throws {
        let server = try await FakePostgres()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        let error = try await failure { try await session.execute(FakePostgres.endless, options: ExecuteOptions(timeout: .milliseconds(100))) }
        guard case .timeout = error else { return #expect(error == .timeout("")) }
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).flatMap(\.notices) == [])
        #expect(try ssh.launches.count == 1)
    }

    @Test func keysAreReadThroughTheTunnel() async throws {
        let server = try await FakeServers.redis()
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try #require(try await ssh.factory().openSession(for: makeConfig(.redis, at: hidden, ssh: "bastion"), purpose: interactive)
            as? any KeyValueSession)
        try await ssh.drop(under: session)
        try await session.mutate(.delete(keys: [Data("a".utf8)]))
        #expect(try ssh.launches.count == 2)
    }

    // MARK: Transactions

    @Test(arguments: [
        ("begin; select 1", Engine.postgres, true), ("START TRANSACTION", .postgres, true), ("SELECT beginning FROM starts", .postgres, false),
        ("SELECT start_date", .postgres, false), ("/*x*/BEGIN", .postgres, true), ("set autocommit=0", .mysql, true), ("CALL pay(1)", .mysql, true),
        ("COMMIT AND CHAIN", .mysql, true), ("SET @@completion_type = 1", .mysql, true), ("SELECT 1", .mysql, false), ("MULTI", .redis, true), ("watch k", .redis, true),
        ("SELECT 'began', éstart, starting, completion_types", .mysql, false), ("GET begin", .redis, false), ("get multi", .memcached, false), ("db.multi.find()", .mongodb, false),
    ])
    func findsTextsThatMayOpenATransaction(text: String, engine: Engine, expected: Bool) {
        #expect(TransactionWords.appear(in: text, of: engine) == expected)
    }
}
