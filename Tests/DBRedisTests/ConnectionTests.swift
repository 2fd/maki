import DBCore
import DBRedis
import Foundation
import Testing

@Suite("Redis: connecting", .timeLimit(.minutes(1)))
struct ConnectionTests {
    @Test func `Asks for RESP3 and reads the version`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        #expect(await session.serverInfo == ServerInfo(product: "Redis", version: "7.4.0"))
        #expect(await session.currentDatabase == "0")
        #expect(await session.isAlive)
        #expect(server.log.first == ["HELLO", "3"])
        #expect(server.log.contains(["CLIENT", "SETNAME", AppIdentity.bundleIdentifier]))
        try await session.ping()
    }

    /// Requests are "an array consisting of only bulk strings"; `*2 $4 LLEN $6 mylist` is the example of the specification.
    /// The fake server refuses anything else, and arguments keep any byte.
    @Test func `Sends exactly the arguments that were parsed`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.clearLog()
        _ = try await session.execute(#"  set  "a key" "line\r\n*1\r\n$4\r\nPING \x00" "#, options: ExecuteOptions())
        #expect(server.log == [["set", "a key", "line\r\n*1\r\n$4\r\nPING \0"]])
        #expect(server.keyspace["a key"]?.value == .string(bytes("line\r\n*1\r\n$4\r\nPING \0")))
    }

    @Test(arguments: ["2.8.24", "5.0.14"])
    func `Falls back to RESP2 on servers without HELLO`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version, password: "hunter2"))
        server.keyspace.put("h", .hash([(bytes("f"), bytes("v"))]))
        let session = try await server.connect(password: "hunter2")
        #expect(await session.serverInfo.version == version)
        #expect(server.log.contains(["AUTH", "hunter2"]))
        #expect(try await session.run("HGETALL h").texts == [["f", "v"]])
    }

    /// `-NOPROTO sorry, this protocol version is not supported.` is the example of the specification.
    @Test func `Falls back when the server refuses the protocol version`() async throws {
        let server = try await FakeRedis()
        server.on("HELLO", reply: "-NOPROTO sorry, this protocol version is not supported.\r\n")
        let session = try await server.connect()
        #expect(try await session.run("PING").texts == [["PONG"]])
    }

    @Test func `Logs in with an ACL user, or as the default user`() async throws {
        let server = try await FakeRedis(.init(password: "secret", users: ["ana": "pass word"]))
        _ = try await server.connect(username: "ana", password: "pass word")
        #expect(server.log.last { $0[0] == "HELLO" } == ["HELLO", "3", "AUTH", "ana", "pass word"])
        _ = try await server.connect(password: "secret")
        #expect(server.log.last { $0[0] == "HELLO" } == ["HELLO", "3", "AUTH", "default", "secret"])
    }

    @Test func `Before Redis 6 the username is only decoration`() async throws {
        let server = try await FakeRedis(.init(version: "5.0.14", password: "hunter2"))
        let session = try await server.connect(username: "h", password: "hunter2")
        try await session.ping()
    }

    @Test(arguments: ["5.0.14", "7.4.0"], ["ana", nil])
    func `Failed logins say why without the password`(version: String, username: String?) async throws {
        let server = try await FakeRedis(.init(version: version, password: "right"))
        let error = await failure { try await server.connect(username: username, password: "wr0ng-secret") }
        #expect(error?.isAuthentication == true)
        #expect(error?.message.contains("wr0ng-secret") == false)
        #expect(error?.message.contains("password") == true)
    }

    /// Servers quote the arguments of commands they do not know.
    @Test func `A server without AUTH does not leak the password`() async throws {
        let server = try await FakeRedis(.init(missing: ["HELLO", "AUTH"]))
        let error = await failure { try await server.connect(username: "ana", password: "wr0ng-secret") }
        #expect(error?.isAuthentication == true)
        #expect("\(String(describing: error))".contains("wr0ng") == false)
    }

    @Test func `A server that repeats the password in its own words does not leak it`() async throws {
        let server = try await FakeRedis(.init(missing: ["HELLO"]))
        server.on("AUTH", reply: "-ERR the login wr0ng-secret is not valid\r\n")
        #expect(await failure { try await server.connect(password: "wr0ng-secret") } == .authentication("The server rejected the login."))
    }

    @Test(arguments: ["5.0.14", "7.4.0"])
    func `A missing password is an authentication error`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version, password: "right"))
        #expect(await failure { try await server.connect() } == .authentication("The server needs a password."))
    }

    @Test func `Shows the reason that a server gives before hanging up`() async throws {
        let protected = try await FakeRedis(.init(farewell: "-DENIED Redis is running in protected mode.\r\n"))
        #expect(await failure { try await protected.connect() } == .connection("Redis is running in protected mode."))
        let full = try await FakeRedis(.init(farewell: "-ERR max number of clients reached\r\n"))
        #expect(await failure { try await full.connect() } == .connection("max number of clients reached"))
    }

    @Test func `Something that is not Redis is a protocol error`() async throws {
        let server = try await FakeRedis(.init(farewell: "HTTP/1.1 400 Bad Request\r\n\r\n"))
        #expect(await failure { try await server.connect() }?.isProtocolViolation == true)
    }

    @Test func `A server that never answers times out`() async throws {
        let server = try await FakeRedis()
        server.on("HELLO", .silence)
        #expect(await failure { try await server.connect(timeout: .milliseconds(300)) }?.isTimeout == true)
    }

    @Test(arguments: [
        ("valkey_version:8.0.1\r\nserver_name:valkey\r\n", "Valkey", "8.0.1"),
        ("dragonfly_version:df-v1.23.0\r\n", "Dragonfly", "1.23.0"),
        ("executable:/usr/local/bin/keydb-server\r\n", "KeyDB", "7.4.0"),
        ("upstash_version:1.10.5\r\n", "Upstash", "1.10.5"),
    ])
    func `Recognises compatible servers`(info: String, product: String, version: String) async throws {
        let server = try await FakeRedis(.init(extraInfo: info))
        #expect(await (try server.connect()).serverInfo == ServerInfo(product: product, version: version))
    }

    @Test func `Works for users who may only read`() async throws {
        let server = try await FakeRedis(.init(databases: nil, forbidden: ["INFO", "CLIENT", "COMMAND"]))
        let session = try await server.connect()
        #expect(await session.serverInfo == ServerInfo(product: "Redis", version: "7.4.0"))
        #expect(try await session.listDatabases().count == 16)
    }

    // MARK: Databases

    @Test func `Selects the database of the connection`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(bytes("three")), in: 3)
        let session = try await server.connect(database: "3")
        #expect(await session.currentDatabase == "3")
        #expect(try await session.run("GET k").texts == [["three"]])
        #expect(await failure { try await server.connect(database: "99") }?.serverError?.message == "DB index is out of range")
        #expect(await failure { try await server.connect(database: "main") }?.isUnsupported == true)
    }

    @Test func `Follows SELECT and useDatabase`() async throws {
        let session = try await FakeRedis().keptAlive { try await $0.connect() }
        _ = try await session.value.run("SELECT 5")
        #expect(await session.value.currentDatabase == "5")
        #expect(await failure { try await session.value.run("SELECT 99") }?.serverError != nil)
        #expect(await session.value.currentDatabase == "5")
        try await session.value.useDatabase("2")
        #expect(await session.value.currentDatabase == "2")
        #expect(await failure { try await session.value.useDatabase("-1") }?.isUnsupported == true)
    }

    @Test func `Lists the configured databases, or the ones it can know about`() async throws {
        let configured = try await FakeRedis(.init(databases: 4))
        #expect(try await configured.connect().listDatabases() == ["0", "1", "2", "3"])
        let forbidden = try await FakeRedis(.init(databases: nil))
        forbidden.keyspace.put("k", .string(Data()), in: 40)
        #expect(try await forbidden.connect().listDatabases() == (0..<16).map(String.init) + ["40"])
        let cluster = try await FakeRedis(.init(mode: "cluster"))
        #expect(try await cluster.connect().listDatabases() == ["0"])
    }

    @Test func `Has no tables`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let table = ObjectRef(name: "t")
        #expect(try await session.listSchemas().isEmpty)
        #expect(try await session.listObjects(schema: nil).isEmpty)
        #expect(await failure { try await session.describe(table) }?.isUnsupported == true)
        #expect(await failure { try await session.browse(BrowseRequest(object: table)) }?.isUnsupported == true)
        #expect(await failure { try await session.apply(ChangeSet(object: table, columns: [], changes: [])) }?.isUnsupported == true)
    }
}

/// A session with the server that it needs.
struct Kept<Value: Sendable>: Sendable {
    let value: Value
    let server: FakeRedis
}

extension FakeRedis {
    func keptAlive<Value>(_ make: (FakeRedis) async throws -> Value) async throws -> Kept<Value> { Kept(value: try await make(self), server: self) }
}
