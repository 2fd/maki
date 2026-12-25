import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

/// Atlas and the services that imitate a server (ATL-3, ATL-4), and who stops the changes (D14).
@Suite(.timeLimit(.minutes(1)))
struct ServiceTests {
    private static let users = ObjectRef(name: "users", kind: .collection)

    /// A session that believes that the server has this name.
    private func connect(_ server: FakeServer, host: String, purpose: SessionPurpose = .interactive(readOnly: false), user: FakeDatabase.User? = nil,
                         options: [String: String] = [:]) async throws -> MongoSession {
        let config = ConnectionConfig.mongo([HostPort(host: host, port: 27017)], username: user?.name, password: user?.password, options: options.merging(["authSource": "admin"]) { $1 })
        return try await MongoSession.connect(config: config, purpose: purpose, endpoint: server.endpoint, tlsServerName: host, connectTimeout: .seconds(5))
    }

    private static let hosts: [(String, String)] = [
        ("cluster0-shard-00-00.ab1cd.mongodb.net", "MongoDB Atlas"), ("archive-ab1cd.a.query.mongodb.net", "Atlas Data Federation"),
        ("shop.cluster-ab1cd.us-east-1.docdb.amazonaws.com", "Amazon DocumentDB"), ("Shop.mongo.cosmos.azure.com", "Azure Cosmos DB"),
        ("shop.global.mongocluster.cosmos.azure.com", "Azure DocumentDB"), ("f116.nam5.firestore.goog", "Firestore"), ("mongodb.net.example.com", "MongoDB"),
    ]
    @Test(arguments: hosts) func recognizesTheService(host: String, product: String) async throws {
        let session = try await connect(try await FakeDatabase().start(), host: host)
        #expect(await session.serverInfo == ServerInfo(product: product, version: "8.0.4"))
        #expect(session.chargesForReading == ["Atlas Data Federation", "Firestore"].contains(product))
    }

    /// The name that Azure gives has to arrive as it is, and what the strings of these services have and the driver does not use is not an error.
    @Test func stringsOfOtherServices() async throws {
        let user = FakeDatabase.User(name: "contoso", mechanisms: ["SCRAM-SHA-1"]), server = try await FakeDatabase(user: user).start()
        _ = try await connect(server, host: "contoso.mongo.cosmos.azure.com", user: user, options: ["appName": "@contoso@", "retrywrites": "false", "maxIdleTimeMS": "120000"])
        #expect(server.requests.first?.command["client"]?.documentValue?["application"] == ["name": "@contoso@"])
        let ferret = FakeDatabase.User(mechanisms: ["SCRAM-SHA-256"])
        _ = try await connect(try await FakeDatabase(user: ferret).start(), host: "127.0.0.1", user: ferret, options: ["authMechanism": "SCRAM-SHA-256"])
    }

    // MARK: Data Federation

    private func federation() async -> FakeDatabase {
        let database = FakeDatabase(collections: ["users": documents(0..<300)])
        await database.addView("active", documents(0..<1))
        await database.configure { ($0.isFederated, $0.buildInfo) = (true, ["dataLake": ["version": "v20260101", "gitVersion": "abc"]]) }
        // Nobody documents what it answers to them.
        for command in ["count", "listIndexes", "distinct"] { await database.override(command, .hangUp) }
        return database
    }

    /// Also when the name of the host does not say it.
    @Test(arguments: ["archive-ab1cd.a.query.mongodb.net", "data.example.com"]) func readsNothingThatNobodyAskedFor(host: String) async throws {
        let server = try await federation().start(), session = try await connect(server, host: host)
        #expect(await session.serverInfo == ServerInfo(product: "Atlas Data Federation", version: "v20260101"))
        #expect(try await session.listObjects(schema: nil).map(\.estimatedRows) == [nil, nil])
        let structure = try await session.describe(Self.users)
        #expect(structure.columns.isEmpty && structure.identityColumns.isEmpty && structure.indexes.isEmpty)
        #expect(structure.ddl?.contains("Atlas Data Federation has no indexes") == true && structure.ddl?.contains("charges for each read") == true)
        #expect(try await session.describe(ObjectRef(name: "active", kind: .view)).ref.kind == .view)
        #expect(Set(server.commands.map { $0.first?.key }) == ["listCollections"])
        #expect(server.commands.allSatisfy { Set($0.map(\.key)).isSubset(of: ["listCollections", "filter", "$db"]) })
        // Only when somebody asks for it, and with the command that is documented for it.
        #expect(try await session.count(Self.users, filter: .none) == RowCount(value: 300, isEstimate: false))
        #expect(server.commands.last?.first?.key == "aggregate")
    }

    /// It does not say that it knows `ping`.
    @Test func answersToAPing() async throws {
        let database = await federation()
        await database.override("ping", .reply(["ok": 0, "code": 59, "codeName": "CommandNotFound", "errmsg": "no such command"]))
        try await connect(try await database.start(), host: "archive-ab1cd.a.query.mongodb.net").ping()
    }

    /// What the user asks for goes without the options that these commands do not take.
    @Test func runsWhatTheUserAsksFor() async throws {
        let database = await federation(), server = try await database.start()
        let session = try await connect(server, host: "archive-ab1cd.a.query.mongodb.net")
        #expect(try await session.browse(BrowseRequest(object: Self.users, limit: 10)).rows.count == 10)
        #expect(try await session.execute("db.users.countDocuments({})", options: ExecuteOptions(timeout: .seconds(9))).first?.rows == [[.int(300)]])
        #expect(server.commands.last?["maxTimeMS"] != nil)
        await database.override("count", nil)
        _ = try await session.execute("db.runCommand({count: 'users', query: {}})", options: ExecuteOptions(timeout: .seconds(9)))
        #expect(server.commands.last?.body == ["count": "users", "query": [:]])
    }

    @Test func hasNoCopies() async throws {
        let session = try await connect(try await federation().start(), host: "archive-ab1cd.a.query.mongodb.net"), file = try ScratchFile()
        #expect(await failure { try await session.dump(DumpRequest(format: .mongoArchive), to: DumpWriter(file.descriptor)) { _ in } }?.kind == .unsupported)
        #expect(try file.content.isEmpty)
    }

    /// Its operations have no number of a connection: only a name that nobody else has says which one it is.
    @Test func cancelsInDataFederation() async throws {
        let database = await federation(), server = try await database.start()
        let session = try await connect(server, host: "archive-ab1cd.a.query.mongodb.net", options: ["appName": String(repeating: "ñ", count: 90)])
        let query = Task { await failure { try await session.execute("db.slow.find()", options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations == [5000])
        #expect(await session.isAlive)
        let names = await database.applicationNames
        #expect(Set(names.values).count == names.count && names.values.allSatisfy { $0.utf8.count <= 128 })

        // Without that name, only hanging up is left.
        let other = await federation(), alias = try await connect(try await other.start(), host: "data.example.com")
        let slow = Task { await failure { try await alias.execute("db.slow.find()", options: ExecuteOptions()) } }
        try await eventually { await other.slowOperationCount == 1 }
        await alias.cancel()
        #expect(await slow.value == .cancelled)
        #expect(await other.killedOperations.isEmpty)
        #expect(await !alias.isAlive)
    }

    // MARK: Free and Flex

    /// They refuse the stage, and have the old command. Its number can be the one of another program with the same user.
    @Test(arguments: [nil, 7] as [Int32?]) func cancelsInASharedCluster(number: Int32?) async throws {
        let database = FakeDatabase()
        await database.configure { ($0.isSharedCluster, $0.proxiedConnection) = (true, number) }
        let server = try await database.start(), session = try await connect(server, host: "cluster0-shard-00-00.ab1cd.mongodb.net")
        let query = Task { await failure { try await session.execute("db.slow.find()", options: ExecuteOptions()) } }
        try await eventually { await database.slowOperationCount == 1 }
        await session.cancel()
        #expect(await query.value == .cancelled)
        #expect(await database.killedOperations == (number == nil ? [5000] : []))
        #expect(await session.isAlive == (number == nil))
        #expect(server.commands.last { $0["currentOp"] != nil }?["$ownOps"] == true)
    }

    private static let limits: [(String, String)] = [
        ("command validate is not allowed in this Atlas tier", "admin, local and config"),
        ("$where is not allowed or the syntax is incorrect, see the Atlas documentation for more information.", "Free and Flex"),
        ("you are over your space quota, using 513 MB of 512 MB", "limit of storage"),
    ]
    @Test(arguments: limits) func limitsAreExplained(message: String, reason: String) async throws {
        let database = FakeDatabase()
        await database.override("find", .reply(["ok": 0, "code": 8000, "codeName": "AtlasError", "errmsg": .string(message)]))
        let session = try await connect(try await database.start(), host: "cluster0-shard-00-00.ab1cd.mongodb.net")
        guard case .server(let error) = await failure({ try await session.execute("db.users.find()", options: ExecuteOptions()) }) else { Issue.record("another error"); return }
        #expect(error.message == message && error.code == "AtlasError" && error.hint?.contains(reason) == true)
    }

    // MARK: Who stops the changes

    private static let user: MongoDocument = ["user": "ana", "db": "admin"]
    private static let reads: MongoDocument = ["resource": ["db": "", "collection": ""], "actions": ["find", "listCollections", "collStats", "killCursors"]]
    private static func status(_ privileges: MongoValue?, users: [MongoDocument] = [user]) -> MongoDocument {
        var status: MongoDocument = ["authenticatedUsers": .array(users.map(MongoValue.document)), "authenticatedUserRoles": [["role": "readAnyDatabase", "db": "admin"]]]
        status["authenticatedUserPrivileges"] = privileges
        return status
    }

    private static let statuses: [(name: String, status: MongoDocument?, isByServer: Bool)] = [
        ("only reads", status([.document(reads), ["resource": ["cluster": true], "actions": ["listDatabases", "inprog"]]]), true),
        ("can insert", status([.document(reads), ["resource": ["db": "shop", "collection": "a"], "actions": ["find", "insert"]]]), false),
        ("unknown action", status([["resource": [:], "actions": ["find", "somethingNew"]]]), false),
        ("any action", status([["resource": ["anyResource": true], "actions": ["anyAction"]]]), false),
        ("no privileges", status([]), false), ("empty actions", status([["resource": [:], "actions": []]]), false), ("not said", status(nil), false),
        ("nobody", status([.document(reads)], users: []), false), ("a user without name", status([.document(reads)], users: [[:]]), false),
        ("malformed list", status("find"), false), ("malformed entry", status([.document(reads), 1]), false), ("malformed actions", status([["actions": "find"]]), false),
        ("malformed action", status([["actions": ["find", 1]]]), false), ("old server", nil, false),
    ]
    @Test(arguments: statuses.indices) func onlyAProofCounts(_ index: Int) async throws {
        let (name, status, isByServer) = Self.statuses[index]
        let database = FakeDatabase(user: .init())
        await database.configure { $0.authentication = status }
        let session = try await connect(try await database.start(), host: "db.example.com", purpose: .agent(readOnly: true), user: .init())
        let guarantee = await session.readOnlyGuarantee
        #expect(guarantee.isByServer == isByServer && guarantee.reason != ReadOnlyGuarantee.unchecked.reason, "\(name)")
        #expect(!guarantee.reason.contains("ana") && !guarantee.reason.contains("example"))
        // The app stops them in any case.
        #expect(await failure { try await session.execute("db.users.insertOne({})", options: ExecuteOptions()) }?.kind == .unsupported)
        await session.close()
        #expect(await session.readOnlyGuarantee == .unchecked)
    }

    // MARK: What the user can do (WIN-10)

    @Test func theWindowKnowsWhatTheUserCanDo() async throws {
        let shop: MongoDocument = ["resource": ["db": "shop", "collection": "users"], "actions": ["find", "insert"]]
        let everywhere: MongoDocument = ["resource": ["db": "", "collection": ""], "actions": ["find", "insert", "update", "remove", "createUser"]]
        let none = TablePrivileges(canInsert: false, canUpdate: false, canDelete: false)
        let cases: [(MongoDocument?, UserAccess?, TablePrivileges?)] = [
            (Self.status([.document(Self.reads)]), .readOnly, none),
            (Self.status([.document(Self.reads), .document(shop)]), .readWrite, TablePrivileges(canInsert: true, canUpdate: false, canDelete: false)),
            (Self.status([.document(Self.reads), ["resource": ["db": "blog", "collection": ""], "actions": ["insert"]]]), .readWrite, none),
            (Self.status([.document(everywhere)]), .administrator, TablePrivileges(canInsert: true, canUpdate: true, canDelete: true)),
            (Self.status([["resource": ["anyResource": true], "actions": ["anyAction"]]]), .administrator, TablePrivileges(canInsert: true, canUpdate: true, canDelete: true)),
            (Self.status([]), nil, nil), (nil, nil, nil),
        ]
        for (index, (status, access, table)) in cases.enumerated() {
            let database = FakeDatabase(user: .init())
            await database.configure { $0.authentication = status }
            let session = try await connect(try await database.start(), host: "db.example.com", user: .init())
            #expect(try await session.userAccess() == access, "\(index)")
            #expect(try await session.privileges(on: "users", in: "shop") == table, "\(index)")
        }
    }

    /// A server without access control has no user, and an empty list of privileges.
    @Test func withoutAUserNothingIsProven() async throws {
        let database = FakeDatabase()
        await database.configure { $0.authentication = Self.status([.document(Self.reads)]) }
        let server = try await database.start()
        let session = try await connect(server, host: "db.example.com", purpose: .agent(readOnly: true))
        #expect(await !session.readOnlyGuarantee.isByServer)
        #expect(!server.requests.contains { $0.name == "connectionStatus" })
    }

    @Test func sessionsThatWriteDoNotAsk() async throws {
        let database = FakeDatabase(user: .init())
        await database.configure { $0.authentication = Self.status([.document(Self.reads)]) }
        let server = try await database.start(), session = try await connect(server, host: "db.example.com", user: .init())
        #expect(await session.readOnlyGuarantee == .unchecked)
        #expect(!server.requests.contains { $0.name == "connectionStatus" })
    }

    /// Somebody can give the user more roles meanwhile.
    @Test func asksAgainWhenItReconnects() async throws {
        let database = FakeDatabase(user: .init())
        await database.configure { $0.authentication = Self.status([.document(Self.reads)]) }
        let server = try await database.start(), session = try await connect(server, host: "db.example.com", purpose: .interactive(readOnly: true), user: .init())
        #expect(await session.readOnlyGuarantee.isByServer)
        await database.configure { $0.authentication = Self.status([["resource": [:], "actions": ["find", "update"]]]) }
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(await !session.readOnlyGuarantee.isByServer)
        try await session.ping()
        #expect(await !session.readOnlyGuarantee.isByServer)
    }
}
