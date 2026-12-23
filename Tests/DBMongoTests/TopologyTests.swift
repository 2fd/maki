import DBCore
import DBLanguage
import DBNet
import Synchronization
import Testing
@testable import DBMongo

@Suite(.timeLimit(.minutes(1)))
struct TopologyTests {
    // MARK: DNS
    // https://github.com/mongodb/specifications/blob/master/source/initial-dns-seedlist-discovery/initial-dns-seedlist-discovery.md

    private func srv(_ host: String = "cluster0.mongodb.net", options: [String: String] = [:]) -> ConnectionConfig {
        var config = ConnectionConfig.mongo([HostPort(host: host, port: 27017)], options: options)
        config.usesSRV = true
        return config
    }

    @Test func resolvesSeedsAndOptions() throws {
        let config = srv("Shop.db.example.com.", options: ["AuthSource": "mine"])
        #expect(MongoTopology.srvRecordName(for: config) == "_mongodb._tcp.shop.db.example.com")
        #expect(MongoTopology.srvRecordName(for: srv(options: ["srvServiceName": "custom"])) == "_custom._tcp.cluster0.mongodb.net")
        let records = [SRVRecord(priority: 0, weight: 5, port: 27020, target: "one.db.example.com"), SRVRecord(priority: 0, weight: 5, port: 27017, target: "Two.db.example.com.")]
        let resolved = try MongoTopology.resolve(config, srv: records, txt: ["replicaSet=shop%2D1&authSource=people"])
        #expect(resolved.hosts == [HostPort(host: "one.db.example.com", port: 27020), HostPort(host: "two.db.example.com", port: 27017)])
        #expect(!resolved.usesSRV && resolved.options["AuthSource"] == "mine" && resolved.options["replicaSet"] == "shop-1" && resolved.options["authSource"] == nil)
    }

    @Test(arguments: ["evil.com", "mongodb.net", "xmongodb.net", "cluster0.mongodb.net.evil.com", ""]) func refusesHostsOfOtherDomains(_ host: String) {
        #expect(throws: DBError.self) { try MongoTopology.resolve(srv(), srv: [SRVRecord(priority: 0, weight: 0, port: 27017, target: host)], txt: []) }
    }

    /// With fewer than three parts, the answer needs one more level.
    @Test func shortNames() throws {
        let sibling = SRVRecord(priority: 0, weight: 0, port: 1, target: "mongodb.local"), child = SRVRecord(priority: 0, weight: 0, port: 1, target: "a.mongodb.local")
        #expect(throws: DBError.self) { try MongoTopology.resolve(srv("mongodb.local"), srv: [sibling], txt: []) }
        #expect(try MongoTopology.resolve(srv("mongodb.local"), srv: [child], txt: []).hosts.count == 1)
    }

    static let refusedTexts: [[String]] = [["authSource=a", "replicaSet=b"], ["tls=false"], ["authSource=a&ssl=false"], ["authSource"], ["authSource="], ["srvMaxHosts=1"]]
    @Test(arguments: refusedTexts) func refusesOtherOptions(_ text: [String]) {
        let record = SRVRecord(priority: 0, weight: 0, port: 27017, target: "a.mongodb.net")
        #expect(throws: DBError.self) { try MongoTopology.resolve(srv(), srv: [record], txt: text) }
        #expect(throws: DBError.self) { try MongoTopology.resolve(srv(), srv: [], txt: []) }
    }

    // MARK: Server selection

    /// Servers that know each other.
    private func replicaSet(_ roles: [FakeDatabase.Role]) async throws -> (databases: [FakeDatabase], servers: [FakeServer]) {
        let databases = roles.map { FakeDatabase(role: $0, collections: ["users": documents(0..<3)]) }
        var servers: [FakeServer] = []
        for database in databases { servers.append(try await database.start()) }
        let primary = zip(roles, servers).first { $0.0 == .primary }?.1.endpoint.description
        for (index, database) in databases.enumerated() {
            await database.set(hello: ["hosts": .array(servers.map { .string($0.endpoint.description) }), "primary": .string(primary ?? "127.0.0.1:1"),
                                       "tags": ["node": .string("n\(index)")], "me": .string(servers[index].endpoint.description)])
        }
        return (databases, servers)
    }

    private func select(_ seeds: [HostPort], readOnly: Bool = false, _ options: [String: String] = [:]) async throws -> HostPort {
        try await MongoTopology.selectServer(for: .mongo(seeds, options: options), purpose: .interactive(readOnly: readOnly), connectTimeout: .seconds(3))
    }

    @Test func followsThePrimary() async throws {
        let (_, servers) = try await replicaSet([.secondary, .primary, .secondary])
        for server in servers { #expect(try await select([server.endpoint]) == servers[1].endpoint) }
        #expect(try await select([HostPort(host: "127.0.0.1", port: 1), servers[0].endpoint], ["replicaSet": "rs0"]) == servers[1].endpoint)
    }

    @Test func readPreferenceCountsOnlyForReadOnlySessions() async throws {
        let (_, servers) = try await replicaSet([.primary, .secondary])
        for mode in ["secondary", "secondaryPreferred", "SecondaryPreferred"] {
            #expect(try await select([servers[0].endpoint], readOnly: true, ["readPreference": mode]) == servers[1].endpoint)
            #expect(try await select([servers[1].endpoint], ["readPreference": mode]) == servers[0].endpoint)
        }
        #expect(try await select([servers[1].endpoint], readOnly: true, ["readPreference": "primaryPreferred"]) == servers[0].endpoint)
        #expect(try await select([servers[1].endpoint], readOnly: true) == servers[0].endpoint)
    }

    @Test func fallbacks() async throws {
        let (_, alone) = try await replicaSet([.primary])
        #expect(try await select([alone[0].endpoint], readOnly: true, ["readPreference": "secondaryPreferred"]) == alone[0].endpoint)
        #expect(await failure { try await select([alone[0].endpoint], readOnly: true, ["readPreference": "secondary"]) }?.kind == .connection)
        let (_, orphan) = try await replicaSet([.secondary])
        #expect(try await select([orphan[0].endpoint], readOnly: true, ["readPreference": "primaryPreferred"]) == orphan[0].endpoint)
        let error = await failure { try await select([orphan[0].endpoint]) }
        #expect(error?.kind == .connection && error?.message.contains("rs0") == true && error?.message.contains("directConnection=true") == true)
    }

    @Test func tags() async throws {
        let (_, servers) = try await replicaSet([.primary, .secondary, .secondary])
        let options = ["readPreference": "secondary", "readPreferenceTags": "node:n2"]
        #expect(try await select([servers[0].endpoint], readOnly: true, options) == servers[2].endpoint)
    }

    /// The secondary could serve the reads, but not this session.
    @Test func explainsWhyItNeedsThePrimary() async throws {
        let (_, orphan) = try await replicaSet([.secondary])
        let error = await failure { try await select([orphan[0].endpoint], ["readPreference": "secondary"]) }
        #expect(error?.message.contains("set the connection to Read-only") == true)
        #expect(await failure { try await select([orphan[0].endpoint]) }?.message.contains("Read-only") == false)
    }

    @Test func directConnectionDoesNotAsk() async throws {
        let (_, servers) = try await replicaSet([.secondary, .primary])
        #expect(try await select([servers[0].endpoint], ["directConnection": "true"]) == servers[0].endpoint)
        #expect(servers.allSatisfy { $0.connectionCount == 0 })
        #expect(await failure { try await select(servers.map(\.endpoint), ["directConnection": "true"]) }?.kind == .connection)
    }

    @Test func otherTopologies() async throws {
        let router = try await FakeDatabase(role: .mongos).start(), standalone = try await FakeDatabase().start()
        #expect(try await select([router.endpoint]) == router.endpoint)
        #expect(try await select([standalone.endpoint]) == standalone.endpoint)
        #expect(await failure { try await select([standalone.endpoint], ["replicaSet": "rs0"]) }?.kind == .connection)
        #expect(await failure { try await select([HostPort(host: "127.0.0.1", port: 1)]) }?.kind == .connection)
        let (_, servers) = try await replicaSet([.primary])
        #expect(await failure { try await select([servers[0].endpoint], ["replicaSet": "other"]) }?.message.contains("rs0") == true)
    }

    /// Through a tunnel the address of the server is not the one to connect to.
    @Test func reachesServersThroughTunnels() async throws {
        let real = try await FakeDatabase(role: .primary).start()
        let far = HostPort(host: "db1.internal", port: 27017)
        let endpoint = real.endpoint
        let chosen = try await MongoTopology.selectServer(for: .mongo([far]), purpose: .interactive(readOnly: false), connectTimeout: .seconds(3)) { host in
            #expect(host == far)
            return endpoint
        }
        #expect(chosen == far)
    }

    @Test func aSilentHostDoesNotBlockTheRest() async throws {
        let silent = try await FakeServer { _ in .ignore }
        let (_, servers) = try await replicaSet([.primary])
        #expect(try await select([silent.endpoint, servers[0].endpoint]) == servers[0].endpoint)
        #expect(await failure { try await MongoTopology.selectServer(for: .mongo([silent.endpoint]), purpose: .interactive(readOnly: false), connectTimeout: .milliseconds(500)) }?.kind == .timeout)
    }

    // MARK: Sessions on members

    @Test func secondariesNeedAReadPreference() async throws {
        let (_, servers) = try await replicaSet([.secondary])
        let session = try await connect(servers[0], options: ["directConnection": "true"])
        #expect(try await session.execute("db.users.find()", options: ExecuteOptions()).first?.rows.count == 3)
        #expect(servers[0].commands.last?["$readPreference"] == ["mode": "primaryPreferred"])
        let error = await failure { try await session.execute("db.users.insertOne({})", options: ExecuteOptions()) }
        #expect(error == .server(ServerError(message: "not primary", code: "NotWritablePrimary", hint: "This server is not the primary of its replica set.")))

        let tagged = try await connect(servers[0], purpose: .agent(readOnly: true), options: ["directConnection": "true", "readPreference": "secondary", "readPreferenceTags": "node:n0"])
        _ = try await tagged.execute("db.users.find()", options: ExecuteOptions())
        #expect(servers[0].commands.last?["$readPreference"] == ["mode": "secondary", "tags": [["node": "n0"]]])
    }

    /// The reply is `ok: 1`, and only its details say that the server is not the primary any more.
    static let quietFailovers: [MongoDocument] = [
        ["ok": 1, "n": 0, "writeErrors": [["index": 0, "code": 189, "errmsg": "stepped down"]]],
        ["ok": 1, "n": 1, "nModified": 1, "writeConcernError": ["code": 11602, "errmsg": "stepped down"]],
    ]
    @Test(arguments: quietFailovers) func followsThePrimaryAfterAQuietFailover(_ reply: MongoDocument) async throws {
        let (databases, servers) = try await replicaSet([.primary, .secondary])
        let session = try await connect(servers[0])
        await databases[0].override("update", .reply(reply))
        await databases[0].set(role: .secondary)
        await databases[1].set(role: .primary)
        _ = try? await session.execute("db.users.updateOne({_id: 1}, {$set: {a: 1}})", options: ExecuteOptions())
        _ = try await session.execute("db.users.insertOne({_id: 50})", options: ExecuteOptions())
        #expect(await databases[1].collections["users"]?.count == 4)
    }

    /// On a replica set the primary may have moved while the connection was down, or without dropping it.
    @Test(arguments: [true, false]) func reconnectsToTheNewPrimary(drops: Bool) async throws {
        let (databases, servers) = try await replicaSet([.primary, .secondary])
        let session = try await connect(servers[0])
        await databases[0].set(role: .secondary)
        await databases[1].set(role: .primary)
        if drops {
            servers[0].dropConnections()
            try await eventually { await !session.isAlive }
        } else {
            #expect(await failure { try await session.execute("db.users.insertOne({})", options: ExecuteOptions()) }?.kind == .server)
        }
        _ = try await session.execute("db.users.insertOne({_id: 50})", options: ExecuteOptions())
        #expect(await databases[1].collections["users"]?.count == 4)
        #expect(await databases[0].collections["users"]?.count == 3)
    }
}
