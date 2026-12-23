import DBCore
@testable import DBRedis
import Foundation
import Testing

@Suite("Redis: restores", .timeLimit(.minutes(1)))
struct RestoreTests {
    /// What a restore sends that can change something, without the question that never writes.
    private func writes(_ server: FakeRedis) -> [[String]] { server.log.filter { $0[0] == "RESTORE" && $0[2] != "-1" } }

    // MARK: Keys that exist and keys that expired

    @Test(arguments: ["7.4.0", "4.0.0", "2.8.0"])
    func `Keys that exist stay as they were, and are counted`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("b", .list([bytes("mine")]), ttl: 60_000)
        let mine = server.keyspace["b"]
        let file = try DumpFile.strings(["a": "1", "b": "2", "c": "3"], setup: server.setup)
        let report = try await server.connect().restore(file)
        #expect(report == DumpReport(objects: 0, items: 2, bytes: Int64(try file.content.count), warnings: ["1 key already existed and was not replaced."]))
        #expect(server.keyspace["a"]?.value == .string(bytes("1")))
        #expect(server.keyspace["b"] == mine)
    }

    @Test(arguments: ["7.4.0", "4.0.0"])
    func `Replaces the keys that exist when asked`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("b", .list([bytes("mine")]), ttl: 60_000)
        let report = try await server.connect().restore(DumpFile.strings(["a": "1", "b": "2"], setup: server.setup), replacing: true)
        #expect(report.items == 2)
        #expect(report.warnings.isEmpty)
        #expect(server.keyspace["b"] == Keyspace.Entry(value: .string(bytes("2"))), "without the old expiration")
    }

    /// Redis before 3 cannot do it in one step, and deleting them first could lose them.
    @Test func `Says when the server cannot replace`() async throws {
        let server = try await FakeRedis(.init(version: "2.8.0"))
        server.keyspace.put("a", .string(bytes("mine")))
        let error = await failure { try await server.connect().restore(DumpFile.strings(["a": "1"], setup: server.setup), replacing: true) }
        #expect(error == .unsupported("This server cannot replace keys. Restore without replacing, or delete them first. No key was restored."))
        #expect(server.keyspace["a"]?.value == .string(bytes("mine")))
    }

    /// The clock of the server decides, not the one of this Mac.
    @Test(arguments: ["7.4.0", "4.0.0"], [-7_200_000, 0, 7_200_000])
    func `Expired keys are left out and the others expire when they had to`(version: String, clockOffset: Int) async throws {
        let server = try await FakeRedis(.init(version: version, clockOffset: clockOffset))
        let now = Keyspace.now + clockOffset
        let payload = Keyspace.serialized(.init(value: .string(bytes("v"))), server.setup)
        let file = try DumpFile.sealed([DumpFile.header] + [("gone", now - 1000), ("older", 0), ("oldest", -5), ("soon", now + 60_000), ("never", nil)].map {
            DumpFile.line(key: bytes($0), type: "string", expiresAt: $1, value: payload)
        })
        server.keyspace.put("gone", .string(bytes("newer")))
        let report = try await server.connect().restore(file, replacing: true)
        #expect(report.items == 2)
        #expect(report.warnings == ["3 keys had expired and were not restored."])
        #expect(Set(server.keyspace.databases[0]?.keys.map { $0 } ?? []) == [bytes("gone"), bytes("soon"), bytes("never")])
        #expect(server.keyspace["gone"]?.value == .string(bytes("newer")))
        #expect(server.keyspace["never"]?.expiresAt == nil)
        #expect(abs(try #require(server.keyspace["soon"]?.expiresAt) + clockOffset - now - 60_000) <= (version == "7.4.0" ? 0 : 1000))
    }

    // MARK: Before anything is written

    @Test func `A file that is not complete writes nothing`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let whole = try DumpFile.strings(["a": "1", "b": "2"])
        let inspection = try await RedisDumpFile.inspect(DumpReader(whole.descriptor))
        let content = try whole.content
        server.clearLog()
        for broken in [content.dropLast(), content.prefix(content.count / 2), content + bytes("x"), Data(), content.dropFirst()] {
            let file = try DumpFile(Data(broken))
            let error = await failure { try await session.restore(inspection, from: DumpReader(file.descriptor), options: RestoreOptions()) { _ in } }
            #expect(error?.isFile == true)
        }
        #expect(server.log.isEmpty)
    }

    @Test func `A read-only session writes nothing`() async throws {
        let server = try await FakeRedis()
        for purpose in [SessionPurpose.interactive(readOnly: true), .agent(readOnly: true)] {
            let session = try await server.connect(purpose)
            server.clearLog()
            #expect(await failure { try await session.restore(DumpFile.strings(["a": "1"])) } == .unsupported("This session is read-only."))
            #expect(server.log.isEmpty)
        }
    }

    @Test func `A dump of another engine is refused`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let file = try DumpFile.strings(["a": "1"])
        for format in DumpFormat.allCases where format != .redisKeys {
            let error = await failure {
                try await session.restore(DumpInspection(format: format), from: DumpReader(file.descriptor), options: RestoreOptions()) { _ in }
            }
            #expect(error?.isUnsupported == true)
        }
        #expect(server.keyspace.databases.isEmpty)
    }

    @Test func `A user who may not write finds out before the first key`() async throws {
        for setup in [FakeRedis.Setup(missing: ["RESTORE"]), .init(forbidden: ["RESTORE"])] {
            let server = try await FakeRedis(setup)
            let error = await failure { try await server.connect().restore(DumpFile.strings(["a": "1"])) }
            #expect(error?.isUnsupported == true)
            #expect(error?.message.hasPrefix("This server, or this user, cannot run RESTORE") == true)
            #expect(error?.message.hasSuffix("No key was restored.") == true)
        }
        let replica = try await FakeRedis()
        replica.on("RESTORE", reply: "-READONLY You can't write against a read only replica.\r\n")
        let error = await failure { try await replica.connect().restore(DumpFile.strings(["a": "1"])) }
        #expect(error?.serverError?.code == "READONLY")
        #expect(error?.serverError?.message == "You can't write against a read only replica. No key was restored.")
        #expect(writes(replica).isEmpty)
    }

    // MARK: Keys that fail

    @Test func `Explains that the dump comes from a newer server`() async throws {
        let old = try await FakeRedis(.init(version: "6.2.0"))
        let error = await failure { try await old.connect().restore(DumpFile.strings(["a": "1", "b": "2"])) }
        #expect(error?.serverError?.message == "Redis 6.2.0 cannot read keys of Redis 7.4.0: they come from a newer server, which writes them in another format. "
            + "Restore them into Redis 7.4.0 or later. No key was restored.")
        #expect(error?.serverError?.detail == "The server said: DUMP payload version or checksum are wrong.")
        #expect(old.keyspace.databases.isEmpty)
    }

    @Test func `One key that fails does not stop the others`() async throws {
        let server = try await FakeRedis(.init(hasModules: false, forbiddenPrefix: "secret"))
        let json = DumpFile.line(key: bytes("json"), type: "ReJSON-RL", value: Keyspace.serialized(.init(value: .module("ReJSON-RL", "{}")), server.setup))
        let text = Keyspace.serialized(.init(value: .string(bytes("v"))), server.setup)
        let lines = ["secret:1", "a", "secret:2", "z"].map { DumpFile.line(key: bytes($0), type: "string", value: text) }
        let module = try await server.connect().restore(.sealed([DumpFile.header, json, lines[1]]))
        #expect(module.items == 1)
        #expect(module.warnings == ["1 key could not be restored. The server said: Bad data format. It may lack the module that their type needs."])
        let hidden = try await server.connect().restore(.sealed([DumpFile.header] + lines))
        #expect(hidden.items == 1)
        #expect(hidden.warnings == ["2 keys could not be restored. The server said: No permissions to access a key.", "1 key already existed and was not replaced."])
    }

    @Test func `A cluster node says which keys are not its own, without the address of the others`() async throws {
        let server = try await FakeRedis(.init(mode: "cluster"))
        server.on("RESTORE", after: 1, .raw(bytes("-MOVED 3999 10.0.0.7:6381\r\n")))
        let report = try await server.connect().restore(DumpFile.strings(["a": "1", "b": "2"]))
        #expect(report.items == 0)
        #expect(report.warnings == ["2 keys could not be restored. The cluster keeps them in another node."])
    }

    /// The answer about a key of another node says nothing about what the server understands.
    @Test(arguments: ["7.4.0", "4.0.0"], [["elsewhere", "a", "b"], ["a", "elsewhere", "b"], ["elsewhere:1", "elsewhere:2", "a", "b"]])
    func `Restores the keys of its node wherever the others are in the file`(version: String, names: [String]) async throws {
        let server = try await FakeRedis(.init(version: version, mode: "cluster", movedPrefix: "elsewhere"))
        let text = Keyspace.serialized(.init(value: .string(bytes("v"))), server.setup), expiration = Keyspace.now + 60_000
        let file = try DumpFile.sealed([DumpFile.header] + names.map { DumpFile.line(key: bytes($0), type: "string", expiresAt: expiration, value: text) })
        let report = try await server.connect().restore(file, replacing: true)
        #expect(report.items == 2)
        let count = names.count == 4 ? "2 keys" : "1 key"
        #expect(report.warnings == ["\(count) could not be restored. The cluster keeps them in another node."])
        #expect(Set(server.keyspace.databases[0]?.keys.map(\.self) ?? []) == [bytes("a"), bytes("b")])
        #expect(abs(try #require(server.keyspace["a"]?.expiresAt) - expiration) < 1000)
        #expect(server.log.count { $0[0] == "RESTORE" && $0[2] == "-1" } <= 2, "it asks once, however many keys are elsewhere")
    }

    @Test func `A server without memory stops it, and the error says how far it got`() async throws {
        let server = try await FakeRedis(.init(maximumKeys: 2))
        let error = await failure { try await server.connect().restore(DumpFile.strings(["a": "1", "b": "2", "c": "3", "d": "4"])) }
        #expect(error?.serverError?.code == "OOM")
        #expect(error?.serverError?.message == "command not allowed when used memory > 'maxmemory'. 2 of 4 keys were restored and stay.")
        #expect(server.keyspace.databases[0]?.count == 2)
    }

    // MARK: Ending early

    /// 1,200 keys go in batches of 500.
    private func manyKeys(_ count: Int = 1200) throws -> DumpFile {
        let payload = Keyspace.serialized(.init(value: .string(bytes("v"))), .init())
        return try .sealed([DumpFile.header] + (0..<count).map { DumpFile.line(key: bytes("k\($0)"), type: "string", value: payload) })
    }

    @Test(arguments: [true, false])
    func `Cancelling it reports the keys that are in place`(isFromOutside: Bool) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        // One more for the question of the start.
        server.on("RESTORE", after: 501, .silence)
        let file = try manyKeys()
        let task = Task { try await session.restore(file) }
        try await server.waitFor("RESTORE", times: 1001)
        if isFromOutside { await session.cancel() } else { task.cancel() }
        let report = try await task.value
        #expect(report.items == 500)
        #expect(report.bytes < Int64(try file.content.count))
        #expect(report.warnings == ["The restore was cancelled. 500 of 1200 keys were restored and stay. Up to 500 more may be there too, because the server did not "
            + "answer about them. To go on, restore the file again: the keys in place stay as they are."])
        #expect(await session.isAlive == false, "no late answer may reach another command")

        server.on("RESTORE", nil)
        let rest = try await session.restore(file)
        #expect(rest.items == 200)
        #expect(rest.warnings == ["1000 keys already existed and were not replaced."])
        #expect(server.keyspace.databases[0]?.count == 1200)
    }

    @Test func `Cancelling it before the first key changes nothing`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("TIME", .silence)
        let task = Task { try await session.restore(DumpFile.strings(["a": "1"])) }
        try await server.waitFor("TIME")
        await session.cancel()
        #expect(await failure { try await task.value } == .cancelled)
        #expect(server.keyspace.databases.isEmpty)
    }

    @Test func `Losing the connection says what is known`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("RESTORE", after: 511, .hangUp(after: Data()))
        let error = await failure { try await session.restore(manyKeys()) }
        #expect(error?.isOutcomeUnknown == true)
        // How many answers arrive before the end is up to the network, but none of them is counted twice.
        let numbers = try #require(error?.message.firstMatch(of: /(\d+) of 1200 keys were restored and stay\. Up to (\d+) more may be there too/))
        let (restored, unanswered) = (try #require(Int(numbers.1)), try #require(Int(numbers.2)))
        #expect((500...510).contains(restored))
        #expect(restored + unanswered == 1000)
        #expect(server.connectionCount == 1, "it does not go on through another connection")
        #expect(server.keyspace.databases[0]?.count == 511, "the last one is among those that nobody knows about")
    }

    /// A server closes the connection after a value that is longer than it takes. Its reason must not get lost.
    @Test func `Shows why the server hung up`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("RESTORE", after: 3, .hangUp(after: bytes("-ERR Protocol error: invalid bulk length\r\n")))
        let error = await failure { try await session.restore(DumpFile.strings(["a": "1", "b": "2", "c": "3", "d": "4"])) }
        #expect(error?.serverError?.message.hasPrefix("Protocol error: invalid bulk length. 2 of 4 keys were restored and stay.") == true)
        #expect(error?.serverError?.hint?.contains("proto-max-bulk-len") == true)
    }

    @Test func `A server that stops answering does not hold it for ever`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        await session.limitStalls(to: .milliseconds(300))
        server.on("RESTORE", after: 1, .silence)
        #expect(await failure { try await session.restore(DumpFile.strings(["a": "1"])) }
            == .outcomeUnknown("The server stopped answering. No key was restored. Up to 1 more may be there too, because the server did not answer about them."))
    }

    @Test(arguments: [":1\r\n", "+QUEUED\r\n", "*0\r\n", "$2\r\nOK\r\n"])
    func `Nonsense stops it`(reply: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("RESTORE", after: 1, .raw(bytes(reply)))
        #expect(await failure { try await session.restore(DumpFile.strings(["a": "1"])) }?.isProtocolViolation == true)
        server.on("RESTORE", reply: "+OK\r\n")
        #expect(await failure { try await server.connect().restore(DumpFile.strings(["a": "1"])) }?.isProtocolViolation == true)
    }

    // MARK: Progress

    @Test func `Tells how it goes, first through the file and then through the keys`() async throws {
        let server = try await FakeRedis()
        let file = try manyKeys(), log = ProgressLog()
        let report = try await server.connect().restore(file, progress: log.handler)
        #expect(report.items == 1200)
        let size = Int64(try file.content.count)
        #expect(log.all.last == DumpProgress(current: "Keys", completedObjects: 1200, totalObjects: 1200, bytes: size, totalBytes: size))
        let restoring = log.all.filter { $0.current == "Keys" }
        #expect(zip(restoring, restoring.dropFirst()).allSatisfy { $0.completedObjects <= $1.completedObjects && $0.bytes <= $1.bytes })
        #expect(log.all.allSatisfy { $0.totalBytes == size && $0.bytes <= size })
    }
}
