import DBCore
import DBPostgres
import Foundation
import Testing
@testable import DBDrivers

/// How the servers get the login and the settings that the user chose, or nothing at all.
@Suite(.timeLimit(.minutes(1))) struct LoginTests {
    private let interactive = SessionPurpose.interactive(readOnly: false)

    // MARK: Clouds and certificates

    @Test(arguments: [
        (Engine.redis, Authentication.awsIAM(AWSIdentity())), (.memcached, .googleIAM(GoogleIdentity())), (.mongodb, .awsIAM(AWSIdentity())),
        (.postgres, .google(GoogleCredentials(source: .authorizedUser))), (.mysql, .google(GoogleCredentials(source: .authorizedUser))),
    ])
    func aLoginThatIsNotForTheServerIsNotIgnored(engine: Engine, authentication: Authentication) async throws {
        let server = try await FakeServers.listener(for: engine)
        var config = makeConfig(engine, at: server.endpoint)
        config.authentication = authentication
        #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: interactive) }
            == .unsupported("This app cannot log in to \(engine.displayName) with that kind of cloud account. Choose another login in the settings of the connection."))
        #expect(server.connectionCount == 0)
    }

    /// Both drivers ask the tool of the cloud by themselves. These stop before that, so no tool runs here.
    @Test(arguments: [Engine.postgres, .mysql]) func theLoginOfACloudReachesTheDriver(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine)
        var config = makeConfig(engine, at: server.endpoint, tls: .verifyFull)
        config.authentication = .awsIAM(AWSIdentity(profile: "work"))
        guard case .authentication(let message) = try await failure({ try await SessionFactory().openSession(for: config, purpose: interactive) }) else { return #expect(Bool(false)) }
        #expect(message.contains("rds.amazonaws.com"))
        // Anybody could get the password.
        config.authentication = .googleIAM(GoogleIdentity())
        config.tls.mode = .require
        guard case .tls(let reason) = try await failure({ try await SessionFactory().openSession(for: config, purpose: interactive) }) else { return #expect(Bool(false)) }
        #expect(reason.contains("verify-full") && server.connectionCount == 0)
    }

    @Test(arguments: Engine.allCases.filter(\.hasServers)) func aClientCertificateReachesEveryDriver(engine: Engine) async throws {
        let server = try await FakeListener { peer in
            if engine == .postgres { _ = try await peer.read(8); peer.send("S") }
            if engine == .mysql { peer.send(FakeServers.mySQLPacket(FakeServers.mySQLGreeting(offersTLS: true), sequence: 0)) }
            while true { _ = try await peer.readSome() }
        }
        var config = makeConfig(engine, at: server.endpoint, tls: .require)
        config.tls.clientIdentity = ClientIdentity(format: .pem, certificate: Data("not a certificate".utf8))
        // Only the code that sends it looks at it.
        guard case .tls(let message) = try await failure({ try await SessionFactory(connectTimeout: .seconds(5)).openSession(for: config, purpose: interactive) }) else { return #expect(Bool(false)) }
        #expect(message.contains("certificate"))
        config.tls.mode = .disable
        #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: interactive) }
            == .tls("The connection has a client certificate, which is only sent with TLS. Turn TLS on, or remove the certificate."))
    }

    /// D13
    @Test func eachOneLogsInWithItsOwnPassword() async throws {
        let server = try await FakePostgres(password: "for-agents")
        var config = makeConfig(.postgres, at: server.listener.endpoint, password: "for-the-user")
        config.agentCredentials = AgentCredentials(username: "agent", password: "for-agents")
        let session = try await SessionFactory().openSession(for: config, purpose: .agent(readOnly: false))
        await session.close()
        #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: interactive) } == .authentication("password authentication failed for user \"app\""))
        // Theirs is wrong, and they do not get the one of the user.
        config.password = "for-agents"
        config.agentCredentials?.password = "wrong"
        #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: .agent(readOnly: false)) }
            == .authentication("password authentication failed for user \"agent\""))
    }

    // MARK: Parameters (SVC-2)

    @Test(arguments: [(Engine.postgres, "sslcrl", "/revoked.pem"), (.mysql, "sessionVariables", "sql_safe_updates=1"), (.redis, "proxyHost", "10.0.0.1"), (.mongodb, "tlsCertificateKeyFile", "/me.pem")])
    func aParameterThatProtectsAndNobodyAppliesStopsTheConnection(engine: Engine, name: String, value: String) async throws {
        let server = try await FakeServers.listener(for: engine)
        var config = makeConfig(engine, at: server.endpoint)
        config.options = ["zzz": "1", name: value]
        let problem = try #require(config.parameterProblems.first)
        for purpose in [interactive, .agent(readOnly: true)] {
            #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: purpose) } == .unsupported(problem.message))
        }
        #expect(server.connectionCount == 0 && problem.parameter == name)
        // The rest are only a note in the form.
        config.options = ["zzz": "1"]
        await (try SessionFactory().openSession(for: config, purpose: interactive)).close()
    }

    /// Either this app refuses it, or the driver applies it: `AppliedParameters` says which one.
    @Test(arguments: [("target_session_attrs", "standby"), ("channel_binding", "require")]) func whatTheConnectionAsksForIsNeverIgnored(name: String, value: String) async throws {
        let server = try await FakePostgres()
        var config = makeConfig(.postgres, at: server.listener.endpoint, password: "x")
        await (try SessionFactory().openSession(for: config, purpose: interactive)).close()
        config.options = [name: value]
        _ = try await failure { try await SessionFactory().openSession(for: config, purpose: interactive) }
    }

    // MARK: Several servers (PG-2)

    @Test func postgresGoesOnToTheNextServer() async throws {
        let server = try await FakePostgres(), session: any DatabaseSession
        var config = makeConfig(.postgres, at: HostPort(host: "127.0.0.1", port: closedPort))
        config.hosts.append(server.listener.endpoint)
        session = try await SessionFactory().openSession(for: config, purpose: interactive)
        #expect(await (session as? PostgresSession)?.serverAddress == server.listener.endpoint)
        await session.close()
    }

    private let second = HostPort(host: "replica.internal", port: 7001)

    @Test func eachServerHasItsTunnelAndOnlyTheOneInUseStays() async throws {
        let server = try await FakePostgres(), ssh = try FakeSSH(routes: [second.description: server.port])
        var config = makeConfig(.postgres, at: hidden, ssh: "bastion", database: "shop")
        config.hosts.append(second)
        let session = try await ssh.factory().openSession(for: config, purpose: interactive)
        #expect(try ssh.launches.map(\.server) == [hidden.description, second.description])
        try await waitUntil { try ssh.running.map(\.server) == [second.description] }

        // Its driver opens another connection to change the database, and goes through the same tunnel.
        try await session.useDatabase("archive")
        #expect(server.databases == ["shop", "archive"])
        #expect(try ssh.launches.count == 2)

        try await ssh.drop(under: session)
        #expect(try await session.value(of: "SELECT 1") == "1")
        #expect(await session.currentDatabase == "archive")
        #expect(await session.isAlive)
        #expect(try ssh.launches.map(\.server) == [hidden, second, hidden, second].map(\.description))
        await session.close()
        try await waitUntil { try ssh.running.isEmpty }
    }

    @Test func errorsNameEveryServerBehindTheTunnel() async throws {
        let server = try await FakePostgres(password: "right"), ssh = try FakeSSH(routes: [second.description: server.port])
        var config = makeConfig(.postgres, at: hidden, ssh: "bastion", password: "wrong")
        config.hosts.append(second)
        #expect(try await failure { try await ssh.factory().openSession(for: config, purpose: interactive) } == .authentication("password authentication failed for user \"app\""))
        let none = try FakeSSH(routes: [:])
        let message = try await failure { try await none.factory().openSession(for: config, purpose: interactive) }.localizedDescription
        #expect(message.contains("db.internal:7000, replica.internal:7001") && !message.contains("127.0.0.1"))
    }

    /// `hostaddr` is where the SSH host has to go, and the name is still for TLS and for people.
    @Test func theTunnelGoesToTheAddressOfTheServer() async throws {
        let server = try await FakePostgres(), ssh = try FakeSSH(routes: ["10.0.0.5:7000": server.port])
        var config = makeConfig(.postgres, at: hidden, ssh: "bastion")
        config.options = ["hostaddr": "10.0.0.5"]
        let session = try await ssh.factory().openSession(for: config, purpose: .agent(readOnly: false))
        #expect(try ssh.launches.map(\.server) == ["10.0.0.5:7000"])
        #expect(await session.isAlive)
        await session.close()
    }

    @Test(arguments: [Engine.postgres, .mysql]) func aSocketIsNotLookedForBehindATunnel(engine: Engine) async throws {
        let ssh = try FakeSSH(routes: [:])
        let config = makeConfig(engine, at: HostPort(host: "/tmp/socket", port: 5432), ssh: "bastion")
        #expect(try await failure { try await ssh.factory().openSession(for: config, purpose: interactive) }
            == .unsupported("A Unix socket is on this Mac, so it cannot be reached through an SSH tunnel."))
        #expect(try ssh.launches.isEmpty)
    }

    // MARK: Who guarantees it (D14)

    /// A session that says nothing does not promise anything for its server.
    @Test func nobodyPromisesWhatWasNotChecked() async throws {
        let server = try await FakeServers.listener(for: .redis)
        #expect(try await Visit(makeConfig(.redis, at: server.endpoint), as: .agent(readOnly: true)).guarantee == .unchecked)
        withExtendedLifetime(server) {}
    }
}
