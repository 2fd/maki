import DBCore
import DBLanguage
import DBNet
import Synchronization
import Testing
@testable import DBMongo

/// Load balancers, ordered tags and names that change (ATL-2).
@Suite(.timeLimit(.minutes(1)))
struct AtlasTopologyTests {
    private static let name = "cluster0.ab1cd.mongodb.net"

    private func srv(_ options: [String: String] = [:]) -> ConnectionConfig {
        var config = ConnectionConfig.mongo([HostPort(host: Self.name, port: 27017)], options: options)
        config.usesSRV = true
        return config
    }

    private func record(_ port: Int = 27017, _ host: String = "a.ab1cd.mongodb.net") -> SRVRecord { SRVRecord(priority: 0, weight: 0, port: port, target: host) }

    // MARK: Load balancers
    // https://github.com/mongodb/specifications/blob/master/source/load-balancers/load-balancers.md

    @Test func dnsCanAskForALoadBalancer() async throws {
        let resolved = try MongoTopology.resolve(srv(), srv: [record(1024)], txt: ["authSource=admin&loadBalanced=true"])
        #expect(try MongoOptions(resolved).isLoadBalanced)
        // Without asking: nobody listens there.
        #expect(try await MongoTopology.selectServer(for: resolved, purpose: .agent(readOnly: true), connectTimeout: .seconds(1)) == HostPort(host: "a.ab1cd.mongodb.net", port: 1024))
        // The connection wins.
        #expect(try !MongoOptions(MongoTopology.resolve(srv(["loadbalanced": "false"]), srv: [record()], txt: ["loadBalanced=true"])).isLoadBalanced)
        #expect(await failure { try await select(MongoTopology.resolve(srv(), srv: [record(1024), record(1025)], txt: ["loadBalanced=true"])) }?.message.contains("exactly one host") == true)
    }

    private func select(_ config: ConnectionConfig) async throws -> HostPort {
        try await MongoTopology.selectServer(for: config, purpose: .interactive(readOnly: false), connectTimeout: .seconds(1))
    }

    @Test(arguments: [["replicaSet": "rs0"], ["directConnection": "true"], ["srvMaxHosts": "2"]]) func whatDoesNotGoWithALoadBalancer(_ options: [String: String]) async {
        let name = options.keys.first ?? ""
        let error = await failure { try await select(.mongo(options: options.merging(["loadBalanced": "true"]) { $1 })) }
        #expect(error?.kind == .unsupported && error?.message.contains(name) == true)
    }

    @Test func aLoadBalancerIsARouter() async throws {
        let database = FakeDatabase(collections: ["users": documents(0..<3)])
        await database.configure { $0.serviceID = .generate() }
        let server = try await database.start()
        let options = ["loadBalanced": "true", "readPreference": "secondaryPreferred"]
        let session = try await connect(server, options: options)
        _ = try await session.execute("db.users.find()", options: ExecuteOptions())
        // The old name of the command is not allowed.
        #expect(server.requests.first?.name == "hello" && server.requests.first?.command["loadBalanced"] == true)
        #expect(!server.requests.contains { $0.name == "isMaster" })
        #expect(server.commands.last?["$readPreference"] == ["mode": "secondaryPreferred"])
        #expect(await session.link.server.supportsTransactions)
    }

    /// Without the identifier, the commands of a cursor could go to several servers.
    @Test func aServerWithoutLoadBalancerIsRefused() async throws {
        let server = try await FakeDatabase(role: .mongos).start()
        #expect(await failure { try await connect(server, options: ["loadBalanced": "true"]) }?.message.contains("loadBalanced=true") == true)
        #expect(server.requests.count == 1)
    }

    /// The other way around, the server says it.
    @Test func explainsAMissingOption() async throws {
        let database = FakeDatabase()
        await database.override("isMaster", .reply(["ok": 0, "code": 354, "codeName": "LoadBalancerSupportMismatch", "errmsg": "The server is being accessed through a load balancer"]))
        let server = try await database.start()
        guard case .server(let error) = await failure({ try await connect(server) }) else { Issue.record("another error"); return }
        #expect(error.hint?.contains("loadBalanced=true") == true)
    }

    /// Each connection can reach another router, where the same number is somebody else.
    @Test(arguments: [true, false]) func stopsWorkOnlyInTheSameRouter(isSame: Bool) async throws {
        let database = FakeDatabase()
        await database.configure { $0.serviceID = .generate() }
        let session = try await connect(try await database.start(), options: ["loadBalanced": "true"])
        let query = Task { await failure { try await session.execute("db.slow.find()", options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        if !isSame { await database.configure { $0.serviceID = .generate() } }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations.count == (isSame ? 1 : 0))
        #expect(await session.isAlive == isSame)
    }

    // MARK: Tags

    /// Members with these tags; the first one is the primary.
    private func replicaSet(_ tags: [MongoDocument]) async throws -> [FakeServer] {
        var databases: [FakeDatabase] = [], servers: [FakeServer] = []
        for index in tags.indices {
            databases.append(FakeDatabase(role: index == 0 ? .primary : .secondary))
            servers.append(try await databases[index].start())
        }
        for (index, database) in databases.enumerated() {
            await database.set(hello: ["hosts": .array(servers.map { .string($0.endpoint.description) }), "primary": .string(servers[0].endpoint.description),
                                       "tags": .document(tags[index])])
        }
        return servers
    }

    private static let sets: [(mode: String, tags: String, expected: Set<Int>)] = [
        // What Atlas recommends: the last one, empty, takes any other.
        ("secondary", "nodeType:ANALYTICS;", [2]), ("secondary", "nodeType:NONE;nodeType:ANALYTICS", [2]), ("secondary", "nodeType:NONE;", [1, 2]),
        ("secondary", "nodeType:ELECTABLE,region:EU;nodeType:ANALYTICS", [2]), ("nearest", "nodeType:ANALYTICS;", [2]), ("secondaryPreferred", "nodeType:NONE", [0]),
        ("secondaryPreferred", "nodeType:NONE;nodeType:ANALYTICS;", [2]), ("primaryPreferred", "nodeType:ANALYTICS", [0]), ("secondary", ";nodeType:ANALYTICS", [1, 2]),
        ("primary", "", [0]),
    ]
    @Test(arguments: sets.indices) func tagsAreTriedInOrder(_ index: Int) async throws {
        let (mode, tags, expected) = Self.sets[index]
        let servers = try await replicaSet([["nodeType": "ELECTABLE"], ["nodeType": "ELECTABLE", "region": "US"], ["nodeType": "ANALYTICS", "region": "US"]])
        for seed in servers {
            let config = ConnectionConfig.mongo([seed.endpoint], options: ["readPreference": mode, "readPreferenceTags": tags])
            let chosen = try await MongoTopology.selectServer(for: config, purpose: .agent(readOnly: true), connectTimeout: .seconds(5))
            #expect(expected.contains(servers.firstIndex { $0.endpoint == chosen } ?? -1), "\(mode) \(tags)")
        }
    }

    @Test func noServerHasTheTags() async throws {
        let servers = try await replicaSet([[:], ["nodeType": "ELECTABLE"]])
        let config = ConnectionConfig.mongo([servers[0].endpoint], options: ["readPreference": "secondary", "readPreferenceTags": "nodeType:ANALYTICS"])
        let error = await failure { try await MongoTopology.selectServer(for: config, purpose: .agent(readOnly: true), connectTimeout: .seconds(3)) }
        #expect(error?.message.contains("matches the read preference") == true)
    }

    @Test func routersGetEverySetInOrder() async throws {
        let server = try await FakeDatabase(role: .mongos, collections: ["users": documents(0..<1)]).start()
        let session = try await connect(server, options: ["readPreference": "secondary", "readPreferenceTags": "b:1,a:2;c:3;"])
        _ = try await session.execute("db.users.find()", options: ExecuteOptions())
        #expect(server.commands.last?["$readPreference"] == ["mode": "secondary", "tags": [["a": "2", "b": "1"], ["c": "3"], [:]]])
    }

    @Test(arguments: [["readPreferenceTags": "a:1"], ["readPreference": "secondary", "readPreferenceTags": "a"], ["readPreference": "secondary", "readPreferenceTags": "a:1;:2"]])
    func wrongTags(_ options: [String: String]) {
        #expect(throws: DBError.self) { try MongoOptions(.mongo(options: options)) }
    }

    // MARK: Names that change

    private final class Answers: Sendable {
        let srv = Mutex<[SRVRecord]>([]), txt = Mutex<[String]>([]), names = Mutex<[String]>([])
        let isBroken = Mutex(false)
        func lookup(for original: ConnectionConfig) -> MongoTopology.ServerLookup {
            { [self] _ in
                names.withLock { $0.append(MongoTopology.srvRecordName(for: original)) }
                if isBroken.withLock({ $0 }) { throw DBError.timeout("No answer.") }
                return try MongoTopology.resolve(original, srv: srv.withLock { $0 }, txt: txt.withLock { $0 })
            }
        }
    }

    /// A name whose domain also has the address of this Mac.
    private static let localName = "cluster.0.0.1"

    private func session(at server: FakeServer, _ dns: Answers) async throws -> MongoSession {
        var config = ConnectionConfig.mongo([HostPort(host: Self.localName, port: 27017)])
        config.usesSRV = true
        let resolved = try MongoTopology.resolve(config, srv: [record(server.port, "127.0.0.1")], txt: [])
        return try await MongoSession.connect(config: resolved, purpose: .interactive(readOnly: false), endpoint: server.endpoint, tlsServerName: "127.0.0.1",
                                              connectTimeout: .seconds(5), lookUpAgain: dns.lookup(for: config))
    }

    /// What DNS said before does not stay when the name is looked up again, and what the user wrote does.
    @Test func eachAnswerStartsAgain() throws {
        let original = srv(["authsource": "mine", "w": "majority"])
        let first = try MongoTopology.resolve(original, srv: [record()], txt: ["replicaSet=old&authSource=other"])
        // Nothing of the app is among the options of the user.
        #expect(first.options == ["authsource": "mine", "w": "majority", "replicaSet": "old"])
        let second = try MongoTopology.resolve(original, srv: [record(), record(27018, "b.ab1cd.mongodb.net")], txt: ["authSource=people&replicaSet=new"])
        #expect(second.hosts.map(\.port) == [27017, 27018] && second.options == ["authsource": "mine", "w": "majority", "replicaSet": "new"])
    }

    @Test(arguments: [FakeDatabase.Role.mongos, .primary]) func reconnectsToTheNewServers(role: FakeDatabase.Role) async throws {
        let old = try await FakeDatabase(role: role).start(), new = try await FakeDatabase(role: role, collections: ["users": documents(0..<4)]).start()
        let dns = Answers(), session = try await session(at: old, dns)
        #expect(dns.names.withLock { $0.isEmpty })
        dns.srv.withLock { $0 = [record(new.port, "127.0.0.1")] }
        old.stop()
        try await eventually { await !session.isAlive }
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 4)
        #expect(dns.names.withLock { $0.contains("_mongodb._tcp.\(Self.localName)") })
    }

    /// Without DNS, the routers of the connection are the ones that have the same data.
    @Test func reconnectsToAnotherRouter() async throws {
        let old = try await FakeDatabase(role: .mongos).start(), other = try await FakeDatabase(role: .mongos, collections: ["users": documents(0..<4)]).start()
        let session = try await MongoSession.connect(config: .mongo([old.endpoint, other.endpoint]), purpose: .interactive(readOnly: false), endpoint: old.endpoint,
                                                     tlsServerName: "127.0.0.1", connectTimeout: .seconds(5))
        old.stop()
        try await eventually { await !session.isAlive }
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 4)
    }

    /// DNS that does not answer, or that answers with another domain, does not leave the session without its servers.
    @Test(arguments: [true, false]) func keepsTheOldServersWithoutAGoodAnswer(isBroken: Bool) async throws {
        let server = try await FakeDatabase(role: .mongos, collections: ["users": documents(0..<2)]).start(), stranger = try await FakeDatabase().start()
        let dns = Answers(), session = try await session(at: server, dns)
        dns.isBroken.withLock { $0 = isBroken }
        dns.srv.withLock { $0 = [SRVRecord(priority: 0, weight: 0, port: stranger.port, target: "evil.example.com")] }
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 2)
        #expect(stranger.connectionCount == 0)
    }
}
