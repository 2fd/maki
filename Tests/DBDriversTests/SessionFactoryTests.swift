import DBCore
import DBMemcached
import DBMongo
import DBMySQL
import DBNet
import DBPostgres
import DBRedis
import Foundation
import Synchronization
import Testing
@testable import DBDrivers

@Suite(.timeLimit(.minutes(1))) struct SessionFactoryTests {
    private static let servers: [Engine: ServerInfo] = [
        .postgres: ServerInfo(product: "PostgreSQL", version: "17.2"), .mysql: ServerInfo(product: "MySQL", version: "8.4.5"),
        .redis: ServerInfo(product: "Redis", version: "7.2.4"), .memcached: ServerInfo(product: "Memcached", version: "1.6.21"),
        .mongodb: ServerInfo(product: "MongoDB", version: "8.0.4"),
    ]

    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func picksTheDriverOfTheEngine(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine)
        let session = try await SessionFactory().openSession(for: makeConfig(engine, at: server.endpoint), purpose: .interactive(readOnly: false))
        #expect(await session.serverInfo == Self.servers[engine])
        #expect(session.engine == engine)
        #expect(session.purpose == .interactive(readOnly: false))
        // Without a tunnel there is nothing between the caller and the driver.
        let isDriver = switch engine {
        case .postgres: session is PostgresSession
        case .mysql: session is MySQLSession
        case .redis: session is RedisSession
        case .memcached: session is MemcachedSession
        case .mongodb: session is MongoSession
        case .sqlite, .bigquery: false
        }
        #expect(isDriver)
        await session.close()
        withExtendedLifetime(server) {}
    }

    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func reachesEveryEngineThroughATunnel(engine: Engine) async throws {
        let server = try await FakeServers.listener(for: engine)
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let session = try await ssh.factory().openSession(for: makeConfig(engine, at: hidden, ssh: "bastion"), purpose: .agent(readOnly: false))
        #expect(await session.serverInfo == Self.servers[engine])
        #expect(session.engine == engine)
        #expect(session.purpose == .agent(readOnly: false))
        #expect((session is any KeyValueSession) == engine.isKeyValue)
        #expect(await session.isAlive)
        try await session.ping()
        #expect(try ssh.launches.map(\.server) == [hidden.description])
        #expect(try ssh.launches.map(\.sshHost) == ["bastion"])
        await session.close()
        #expect(await !session.isAlive)
        withExtendedLifetime(server) {}
    }

    /// The certificate has the name of the server, not the one of the local end of the tunnel (ENG-2).
    @Test(arguments: Engine.allCases.filter(\.hasServers))
    func asksForTheOriginalHostInTLS(engine: Engine) async throws {
        let (hellos, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        let server = try await FakeListener { peer in
            switch engine {
            case .postgres:
                _ = try await peer.read(8)
                peer.send("S")
            case .mysql:
                peer.send(FakeServers.mySQLPacket(FakeServers.mySQLGreeting(offersTLS: true), sequence: 0))
                _ = try await peer.read(36)
            case .redis, .memcached, .mongodb, .sqlite, .bigquery: break
            }
            continuation.yield(try await peer.readSome())
        }
        let ssh = try FakeSSH(routes: [hidden.description: server.port])
        let error = try await failure {
            try await ssh.factory().openSession(for: makeConfig(engine, at: hidden, tls: .verifyFull, ssh: "bastion"), purpose: .interactive(readOnly: false))
        }
        #expect(error != .cancelled)
        let hello = try #require(await hellos.first { _ in true })
        // The start of a TLS handshake, whose SNI goes in the clear.
        #expect(hello.starts(with: [22, 3]))
        #expect(String(decoding: hello, as: Unicode.ASCII.self).contains("db.internal"))
    }

    @Test func aConnectionWithoutHostsIsRefused() async throws {
        var config = makeConfig(.postgres, at: hidden)
        config.hosts = []
        #expect(try await failure { try await SessionFactory().openSession(for: config, purpose: .agent(readOnly: true)) }
            == .connection("The connection is not complete. Type a host."))
    }

    // MARK: MongoDB

    /// A set whose members only have names inside the network of the SSH host.
    private func replicaSet(_ names: [String]) async throws -> (members: [FakeMongo], ssh: FakeSSH) {
        var members: [FakeMongo] = []
        for _ in names { members.append(try await FakeMongo()) }
        for (index, member) in members.enumerated() {
            member.member = .init(set: "rs0", isPrimary: index == names.count - 1, hosts: names, primary: names.last)
        }
        return (members, try FakeSSH(routes: Dictionary(uniqueKeysWithValues: zip(names, members.map(\.listener.port)))))
    }

    @Test func findsThePrimaryOfAReplicaSet() async throws {
        let (secondary, primary) = (try await FakeMongo(), try await FakeMongo())
        let hosts = [secondary, primary].map(\.listener.endpoint.description)
        secondary.member = .init(set: "rs0", isPrimary: false, hosts: hosts, primary: hosts[1])
        primary.member = .init(set: "rs0", isPrimary: true, hosts: hosts, primary: hosts[1])
        // Only the secondary is configured.
        let session = try await SessionFactory().openSession(for: makeConfig(.mongodb, at: secondary.listener.endpoint), purpose: .interactive(readOnly: false))
        #expect(session is MongoSession)
        #expect(primary.commands.contains("buildInfo"))
        #expect(!secondary.commands.contains("buildInfo"))
    }

    @Test func findsThePrimaryThroughATunnelForEachMember() async throws {
        let names = ["mongo-a.internal:27017", "mongo-b.internal:27018"]
        let (members, ssh) = try await replicaSet(names)
        let config = makeConfig(.mongodb, at: HostPort(host: "mongo-a.internal", port: 27017), ssh: "bastion")
        let session = try await ssh.factory().openSession(for: config, purpose: .interactive(readOnly: false))
        #expect(members[1].commands.contains("buildInfo"))
        #expect(!members[0].commands.contains("buildInfo"))
        try await session.ping()
        // The tunnel that only served to ask is not needed any more.
        try await waitUntil { try ssh.running.map(\.server) == [names[1]] }
        #expect(try ssh.launches.count == 2)
        #expect(members[1].commands.last == "ping")
    }

    @Test func takesTheServersOfAnSRVNameFromDNS() async throws {
        let names = ["a.example.net:27017", "b.example.net:27018"]
        let (members, ssh) = try await replicaSet(names)
        let dns = DNSLookup { name, _ in
            guard name == "_mongodb._tcp.cluster.example.net" else { return [] }
            return [SRVRecord(priority: 0, weight: 0, port: 27017, target: "a.example.net"), SRVRecord(priority: 0, weight: 0, port: 27018, target: "b.example.net")]
        } txt: { name, _ in name == "cluster.example.net" ? ["replicaSet=rs0"] : [] }
        var config = makeConfig(.mongodb, at: HostPort(host: "cluster.example.net", port: 27017), ssh: "bastion")
        config.usesSRV = true
        let session = try await ssh.factory(dns: dns).openSession(for: config, purpose: .interactive(readOnly: false))
        #expect(await session.isAlive)
        #expect(members[1].commands.contains("buildInfo"))

        // The option from DNS counts: these servers belong to another set.
        let other = DNSLookup(srv: dns.srv) { _, _ in ["replicaSet=other"] }
        let error = try await failure { try await ssh.factory(dns: other).openSession(for: config, purpose: .interactive(readOnly: false)) }
        #expect(error.localizedDescription.contains("not to “other”"))
    }

    /// ATL-2: a session that has to reconnect looks up the name of its connection again. Older versions kept that name among the options, where the text of
    /// a connection without a name could put one, and send the login to other servers.
    @Test(arguments: ["mongodb+srv://cluster.0.0.1/shop?tls=false", "mongodb://ADDRESS/shop?tls=false&resolvedFrom=%20cluster.0.0.1", "mongodb://ADDRESS/shop?tls=false&RESOLVEDFROM=replicaSet%20cluster.0.0.1"])
    func onlyANameIsLookedUpAgain(text: String) async throws {
        let first = try await FakeMongo(), other = try await FakeMongo(), port = Mutex(first.listener.port), names = Mutex<[String]>([])
        let dns = DNSLookup { name, _ in
            names.withLock { $0.append(name) }
            return [SRVRecord(priority: 0, weight: 0, port: port.withLock { $0 }, target: "127.0.0.1")]
        } txt: { _, _ in [] }
        let config = try ConnectionStringParser.parse(text.replacing("ADDRESS", with: first.listener.endpoint.description)).config, usesName = config.usesSRV
        let session = try await SessionFactory(dns: dns, tunnels: TunnelPool()).openSession(for: config, purpose: .interactive(readOnly: false))
        #expect(first.commands.contains("buildInfo") && names.withLock { $0 } == (usesName ? ["_mongodb._tcp.cluster.0.0.1"] : []))

        port.withLock { $0 = other.listener.port }
        first.listener.dropConnections()
        try await waitUntil { await !session.isAlive }
        try await session.ping()
        #expect((usesName ? other : first).commands.last == "ping")
        #expect((other.listener.connectionCount > 0) == usesName && names.withLock { $0.count } == (usesName ? 2 : 0))
    }

    /// Whoever answers DNS must not be able to send the credentials to another domain.
    @Test(arguments: ["evil.example.org", "example.net", "a.example.net.evil.org", "evilexample.net"])
    func refusesServersOutsideTheDomain(target: String) async throws {
        let ssh = try FakeSSH(routes: [:])
        let dns = DNSLookup { _, _ in [SRVRecord(priority: 0, weight: 0, port: 27017, target: target)] } txt: { _, _ in [] }
        var config = makeConfig(.mongodb, at: HostPort(host: "cluster.example.net", port: 27017), ssh: "bastion", password: "s3cret")
        config.usesSRV = true
        let error = try await failure { try await ssh.factory(dns: dns).openSession(for: config, purpose: .interactive(readOnly: false)) }
        #expect(error == .connection("DNS answered with the server “\(target)”, which does not belong to the domain of “cluster.example.net”."))
        #expect(try ssh.launches.isEmpty)
    }

    @Test func reportsWhatDNSSays() async throws {
        var config = makeConfig(.mongodb, at: HostPort(host: "cluster.example.net", port: 27017))
        config.usesSRV = true
        let purpose = SessionPurpose.agent(readOnly: true)
        let nothing = SessionFactory(dns: DNSLookup { _, _ in [] } txt: { _, _ in [] }, tunnels: TunnelPool())
        #expect(try await failure { try await nothing.openSession(for: config, purpose: purpose) }
            == .connection("DNS has no MongoDB servers for “cluster.example.net”."))
        let broken = SessionFactory(dns: DNSLookup { _, _ in throw DBError.timeout("No answer.") } txt: { _, _ in [] }, tunnels: TunnelPool())
        #expect(try await failure { try await broken.openSession(for: config, purpose: purpose) } == .timeout("No answer."))
    }
}
