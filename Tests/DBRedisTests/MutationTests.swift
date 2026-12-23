import DBCore
import DBRedis
import Foundation
import Synchronization
import Testing

@Suite("Redis: editing keys", .timeLimit(.minutes(1)))
struct MutationTests {
    /// `SET … KEEPTTL` exists since 6.0; before, the client has to do the same by other means.
    @Test(arguments: ["7.4.0", "5.0.14"])
    func `Saving a string keeps its expiration`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("k", .string(bytes("old")), ttl: 60_000)
        server.keyspace.put("forever", .string(bytes("old")))
        let session = try await server.connect()
        let value = Data([0x00, 0xFF, 0x0D, 0x0A])
        try await session.mutate(.setString(key: bytes("k"), value: value))
        #expect(server.keyspace["k"]?.value == .string(value))
        let expiration = try #require(server.keyspace["k"]?.expiresAt)
        #expect((50_000...60_500).contains(expiration - Keyspace.now))
        try await session.mutate(.setString(key: bytes("forever"), value: bytes("new")))
        #expect(server.keyspace["forever"] == Keyspace.Entry(value: .string(bytes("new"))))
        #expect(await failure { try await session.mutate(.setString(key: bytes("missing"), value: bytes("new"))) }?.isConflict == true)
        #expect(server.keyspace["missing"] == nil)
    }

    /// Whichever moment the key expires at, it must not come back as one that never does.
    @Test(arguments: [("7.4.0", "TYPE"), ("7.4.0", "SET"), ("5.0.14", "TYPE"), ("5.0.14", "SET"), ("5.0.14", "WATCH"), ("5.0.14", "MULTI"), ("5.0.14", "EXEC")])
    func `Saving a string that has just expired does not bring it back`(version: String, command: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("token", .string(bytes("old")), ttl: 60_000)
        let session = try await server.connect()
        server.on(command, .interference { $0["token"]?.expiresAt = Keyspace.now - 1 })
        let error = await failure { try await session.mutate(.setString(key: bytes("token"), value: bytes("new"))) }
        #expect(error == .conflict("The key no longer exists."))
        server.on(command, nil)
        #expect(try await session.run("TYPE token").texts == [["none"]])
    }

    @Test(arguments: [("7.4.0", "WATCH"), ("7.4.0", "MULTI"), ("7.4.0", "HSET"), ("7.4.0", "EXEC"), ("6.2.0", "WATCH"), ("6.2.0", "HSET"), ("5.0.14", "WATCH")])
    func `Saving a field of a hash that has just expired does not bring it back`(version: String, command: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("h", .hash([(bytes("f"), bytes("1")), (bytes("g"), bytes("2"))]), ttl: 60_000)
        let session = try await server.connect()
        server.on(command, .interference { $0["h"]?.expiresAt = Keyspace.now - 1 })
        #expect(await failure { try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("new"))) }?.isConflict == true)
        server.on(command, nil)
        #expect(try await session.run("TYPE h").texts == [["none"]])
        // Nothing stays watched, so the next transaction of the user does not depend on this key.
        server.keyspace.put("h", .string(Data()))
        #expect(try await session.execute("MULTI\nPING\nEXEC", options: ExecuteOptions()).last?.texts == [["PONG"]])
    }

    /// PTTL answers zero in the last millisecond, which is not the same as no expiration.
    @Test func `On old servers a key in its last millisecond still expires`() async throws {
        let server = try await FakeRedis(.init(version: "5.0.14"))
        server.keyspace.put("k", .string(bytes("old")), ttl: 60_000)
        let session = try await server.connect()
        server.on("PTTL", reply: ":0\r\n")
        try await session.mutate(.setString(key: bytes("k"), value: bytes("new")))
        #expect(server.log.contains(["SET", "k", "new", "XX", "PX", "1"]))
        #expect(server.keyspace["k"]?.expiresAt != nil)
    }

    /// `+@write` does not include WATCH and MULTI, and some proxies lack them.
    @Test(arguments: [FakeRedis.Setup(forbidden: ["WATCH", "UNWATCH", "MULTI", "EXEC"]), .init(missing: ["WATCH", "UNWATCH", "MULTI", "EXEC"])])
    func `Hash fields can be saved without transactions`(setup: FakeRedis.Setup) async throws {
        let server = try await FakeRedis(setup)
        server.keyspace.put("h", .hash([(bytes("f"), bytes("1")), (bytes("g"), bytes("2"))]))
        let session = try await server.connect()
        try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("new")))
        #expect(server.keyspace["h"]?.value == .hash([(bytes("f"), bytes("new")), (bytes("g"), bytes("2"))]))
        #expect(await failure { try await session.mutate(.setHashField(key: bytes("missing"), field: bytes("f"), value: bytes("1"))) }?.isConflict == true)
        #expect(server.keyspace["missing"] == nil)
        // The expiration of the field can only be kept with a transaction.
        server.keyspace["h"]?.fieldExpirations[bytes("f")] = Keyspace.now + 30_000
        let before = server.keyspace["h"]
        #expect(await failure { try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("newer"))) }?.serverError != nil)
        #expect(server.keyspace["h"] == before)
    }

    @Test func `Saving never ends the transaction that the user prepares`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("h", .hash([(bytes("f"), bytes("1"))]))
        let session = try await server.connect()
        _ = try await session.run("WATCH other")
        server.clearLog()
        #expect(await failure { try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("2"))) }?.isUnsupported == true)
        #expect(server.log.isEmpty)
    }

    @Test(arguments: ["7.4.0", "5.0.14"])
    func `Saving a string never replaces another type`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("k", .list([bytes("a")]))
        let session = try await server.connect()
        #expect(await failure { try await session.mutate(.setString(key: bytes("k"), value: bytes("v"))) }?.isConflict == true)
        #expect(server.keyspace["k"]?.value == .list([bytes("a")]))
    }

    @Test func `On old servers a change in between stops the save`() async throws {
        let server = try await FakeRedis(.init(version: "5.0.14"))
        server.keyspace.put("k", .string(bytes("old")), ttl: 60_000)
        let session = try await server.connect()
        let save = KeyMutation.setString(key: bytes("k"), value: bytes("mine"))
        server.on("MULTI", .interference { $0.put("k", .string(bytes("theirs"))) })
        #expect(await failure { try await session.mutate(save) }?.isConflict == true)
        #expect(server.keyspace["k"]?.value == .string(bytes("theirs")))

        server.on("MULTI", nil)
        server.on("WATCH", .interference { $0.put("k", .list([bytes("a")])) })
        #expect(await failure { try await session.mutate(save) }?.isConflict == true)
        #expect(server.keyspace["k"]?.value == .list([bytes("a")]))
        #expect(server.names.last == "UNWATCH")
    }

    @Test func `Editing hash fields keeps the expiration of the field`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("h", .hash([(bytes("f"), bytes("1")), (bytes("g"), bytes("2"))]), ttl: 60_000)
        let fieldExpiration = Keyspace.now + 30_000
        server.keyspace["h"]?.fieldExpirations[bytes("f")] = fieldExpiration
        let session = try await server.connect()
        try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("new")))
        try await session.mutate(.setHashField(key: bytes("h"), field: bytes("added"), value: bytes("3")))
        try await session.mutate(.deleteHashField(key: bytes("h"), field: bytes("g")))
        let entry = try #require(server.keyspace["h"])
        #expect(entry.value == .hash([(bytes("f"), bytes("new")), (bytes("added"), bytes("3"))]))
        #expect(entry.fieldExpirations == [bytes("f"): fieldExpiration])
        #expect(entry.expiresAt != nil)
    }

    /// `WATCH` covers the whole key, but a change to another field is no conflict.
    @Test func `Saving a field does not mind the other fields`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("stats", .hash([(bytes("title"), bytes("old")), (bytes("visits"), bytes("1"))]))
        let expiration = Keyspace.now + 30_000
        server.keyspace["stats"]?.fieldExpirations[bytes("title")] = expiration
        let session = try await server.connect()
        let save = KeyMutation.setHashField(key: bytes("stats"), field: bytes("title"), value: bytes("new"))
        let visits = Mutex(1), last = Mutex(4)
        server.on("MULTI", .interference { keyspace in
            let count = visits.withLock { $0 += 1; return $0 }
            guard count <= last.withLock({ $0 }) else { return }
            keyspace.put("stats", .hash([(bytes("title"), bytes("old")), (bytes("visits"), bytes("\(count)"))]))
            keyspace["stats"]?.fieldExpirations[bytes("title")] = expiration
        })
        try await session.mutate(save)
        #expect(server.names.count { $0 == "MULTI" } == 4)
        #expect(server.keyspace["stats"]?.value == .hash([(bytes("title"), bytes("new")), (bytes("visits"), bytes("4"))]))
        #expect(server.keyspace["stats"]?.fieldExpirations == [bytes("title"): expiration])
        // It ends also when the changes do not.
        last.withLock { $0 = .max }
        #expect(await failure { try await session.mutate(save) }?.isConflict == true)
        // The hash was deleted between two attempts.
        server.on("MULTI", .interference { $0["stats"] = nil })
        #expect(await failure { try await session.mutate(save) } == .conflict("The key no longer exists."))
        #expect(server.keyspace["stats"] == nil)
    }

    @Test func `Editing hash fields works on servers without field expirations`() async throws {
        let server = try await FakeRedis(.init(version: "6.2.0"))
        server.keyspace.put("h", .hash([(bytes("f"), bytes("1"))]))
        server.keyspace.put("s", .string(Data()))
        let session = try await server.connect()
        try await session.mutate(.setHashField(key: bytes("h"), field: bytes("f"), value: bytes("2")))
        #expect(server.keyspace["h"]?.value == .hash([(bytes("f"), bytes("2"))]))
        let error = await failure { try await session.mutate(.setHashField(key: bytes("s"), field: bytes("f"), value: bytes("2"))) }
        #expect(error?.serverError?.code == "WRONGTYPE")
    }

    @Test func `Changes and removes expirations`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(Data()))
        let session = try await server.connect()
        try await session.mutate(.setTTL(key: bytes("k"), ttl: .milliseconds(90_500)))
        let expiration = try #require(server.keyspace["k"]?.expiresAt)
        #expect((80_000...90_500).contains(expiration - Keyspace.now))
        try await session.mutate(.setTTL(key: bytes("k"), ttl: nil))
        #expect(server.keyspace["k"]?.expiresAt == nil)
        try await session.mutate(.setTTL(key: bytes("k"), ttl: nil))
        #expect(await failure { try await session.mutate(.setTTL(key: bytes("missing"), ttl: nil)) }?.isConflict == true)
        #expect(await failure { try await session.mutate(.setTTL(key: bytes("missing"), ttl: .seconds(5))) }?.isConflict == true)
    }

    /// PEXPIRE with zero or a negative number deletes the key.
    @Test(arguments: [Duration.zero, .seconds(-5), .microseconds(10), .seconds(Int64.max)])
    func `An impossible expiration is refused before it reaches the server`(ttl: Duration) async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(Data()))
        let session = try await server.connect()
        #expect(await failure { try await session.mutate(.setTTL(key: bytes("k"), ttl: ttl)) }?.isUnsupported == true)
        #expect(!server.names.contains("PEXPIRE"))
    }

    @Test func `Renaming never replaces another key`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("a", .string(bytes("a")), ttl: 60_000)
        server.keyspace.put("b", .string(bytes("b")))
        let session = try await server.connect()
        #expect(await failure { try await session.mutate(.rename(key: bytes("a"), to: bytes("b"))) }?.isConflict == true)
        #expect(server.keyspace["b"]?.value == .string(bytes("b")))
        try await session.mutate(.rename(key: bytes("a"), to: bytes("c")))
        #expect(server.keyspace["a"] == nil)
        #expect(server.keyspace["c"]?.expiresAt != nil)
        #expect(await failure { try await session.mutate(.rename(key: bytes("missing"), to: bytes("d"))) }?.serverError?.message == "no such key")
    }

    @Test(arguments: [("7.4.0", "UNLINK"), ("3.2.0", "DEL")])
    func `Deletes in batches`(version: String, command: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        let names = (0..<2500).map { "k\($0)" }
        for name in names { server.keyspace.put(name, .string(Data())) }
        server.keyspace.put("other", .string(Data()))
        let session = try await server.connect()
        try await session.mutate(.delete(keys: names.map(bytes)))
        #expect(server.keyspace.databases[0]?.count == 1)
        #expect(server.names.count { $0 == command } == 3)
        try await session.mutate(.delete(keys: []))
    }

    @Test func `A server that refuses writes says why`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(Data()))
        server.on("UNLINK", reply: "-READONLY You can't write against a read only replica.\r\n")
        let session = try await server.connect()
        #expect(await failure { try await session.mutate(.delete(keys: [bytes("k")])) }?.serverError?.code == "READONLY")
        #expect(!server.names.contains("DEL"))
    }
}
