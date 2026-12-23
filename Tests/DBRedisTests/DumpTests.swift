import DBCore
@testable import DBRedis
import Foundation
import System
import Testing

private let snapshotWarning = "Redis has no snapshots: each key is as it was when it was read, and keys that changed during the dump may not match each other."

@Suite("Redis: dumps", .timeLimit(.minutes(1)))
struct DumpTests {
    /// Every command that may appear in the log of a dump. None of them writes.
    private static let reads: Set<String> = ["HELLO", "INFO", "CLIENT", "COMMAND", "SELECT", "SCAN", "DBSIZE", "TIME", "MEMORY", "TYPE", "PTTL", "PEXPIRETIME", "DUMP",
                                             "MULTI", "EXEC"]

    // MARK: What it copies

    @Test(arguments: ["7.4.0", "6.2.0", "2.8.0"], [0, 86_400_000, -5_000])
    func `Copies every type with its expiration, and a restore brings it back`(version: String, clockOffset: Int) async throws {
        let source = try await FakeRedis(.init(version: version, clockOffset: clockOffset))
        let sample = Keyspace.sample()
        source.keyspace.databases = [3: sample, 0: [bytes("other"): .init(value: .string(bytes("database")))]]
        let file = try DumpFile()
        let report = try await source.connect(.interactive(readOnly: true), database: "3").dump(to: file)
        #expect(report == DumpReport(objects: 0, items: sample.count, bytes: Int64(try file.content.count), warnings: [snapshotWarning]))
        #expect(Set(source.names).isSubset(of: Self.reads))
        #expect(source.keyspace.databases[3] == sample)

        let inspection = try await RedisDumpFile.inspect(DumpReader(file.descriptor))
        #expect(inspection.items == sample.count)
        #expect(inspection.source == "Redis \(version)")
        #expect(inspection.database == "3")

        let target = try await FakeRedis(.init(clockOffset: clockOffset))
        let restored = try await target.connect(database: "5").restore(file)
        #expect(restored == DumpReport(objects: 0, items: sample.count, bytes: report.bytes))
        for (key, entry) in sample {
            let copy = try #require(target.keyspace.databases[5]?[key])
            #expect(copy.value == entry.value)
            #expect(copy.fieldExpirations == entry.fieldExpirations)
            #expect((copy.expiresAt == nil) == (entry.expiresAt == nil))
            // Exact with PEXPIRETIME. With PTTL and TIME, the server rounds both.
            #expect(abs((copy.expiresAt ?? 0) - (entry.expiresAt ?? 0)) <= (version == "7.4.0" ? 0 : 100))
        }
        #expect(target.keyspace.databases[0] == nil)
    }

    /// The format, against lines written by hand.
    @Test func `Writes the lines that the documentation tells`() async throws {
        let server = try await FakeRedis(.init(version: "7.0.0"))
        server.keyspace.databases = [2: [Data([0xFF, 0x00]): .init(value: .string(bytes("ab")), expiresAt: 33_177_117_420_000)]]
        let file = try DumpFile()
        _ = try await server.connect(database: "2").dump(to: file)
        let lines = try file.lines
        #expect(lines.count == 3)
        #expect(lines[0].wholeMatch(of: /\{"format":"redisdump","version":1,"product":"Redis","serverVersion":"7\.0\.0","database":2,"clusterNode":false,"createdAt":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"\}/) != nil)
        let payload = Keyspace.serialized(.init(value: .string(bytes("ab"))), server.setup).base64EncodedString()
        #expect(lines[1] == #"{"key":"/wA=","type":"string","expiresAt":33177117420000,"size":26,"value":"\#(payload)"}"#)
        #expect(lines[2].hasPrefix(#"{"end":true,"keys":1,"leftOut":0,"sha256":""#))
        #expect(try file.content.last == UInt8(ascii: "\n"))
    }

    /// The names come from the server, and end up in the window that asks for a restore.
    @Test func `Text of the server never breaks a line`() async throws {
        let server = try await FakeRedis(.init(version: "7.4.0", extraInfo: "valkey_version:8\"\\\u{202E}é" + String(repeating: "x", count: 100) + "\r\n"))
        server.keyspace.put("k", .module("a\"b\\c", "1"))
        let file = try DumpFile()
        _ = try await server.connect().dump(to: file)
        let inspection = try await RedisDumpFile.inspect(DumpReader(file.descriptor))
        #expect(inspection.source?.hasPrefix("Valkey 8??") == true)
        #expect(inspection.warnings == ["Some keys are of types that not every server knows: a?b?c."])
    }

    /// The length of a value decides how its base64 ends and where its parts are cut.
    @Test(arguments: [65_535, 65_536, 65_537, 786_431, 786_432, 786_433, 3_000_000])
    func `Copies values of any length`(length: Int) async throws {
        let value = Data((0..<length).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let server = try await FakeRedis(), target = try await FakeRedis()
        server.keyspace.put("a", .string(value))
        server.keyspace.put("b", .string(value.dropLast()))
        let file = try DumpFile()
        _ = try await server.connect().dump(to: file)
        _ = try await target.connect().restore(file)
        #expect(target.keyspace.databases == server.keyspace.databases)
    }

    /// Longer than what a reply may take in memory: it goes to the file, and comes back, in parts.
    @Test func `Copies values that do not fit in memory`() async throws {
        let value = Data(repeating: 0xA5, count: ReplyBuilder.maximumBytes + 1_000_000)
        let server = try await FakeRedis(), target = try await FakeRedis()
        server.keyspace.put("big", .string(value))
        server.keyspace.put("small", .string(bytes("s")))
        let file = try DumpFile()
        #expect(try await server.connect().dump(to: file).items == 2)
        #expect(try await target.connect().restore(file).items == 2)
        #expect(target.keyspace.databases == server.keyspace.databases)
    }

    @Test(arguments: [true, false])
    func `Copies each key once, in many pages and batches`(repeats: Bool) async throws {
        let server = try await FakeRedis(.init(repeatsInScans: repeats))
        var keys: [Data: Keyspace.Entry] = [:]
        for number in 0..<2500 { keys[bytes("key:\(number)")] = .init(value: .string(bytes("\(number)"))) }
        server.keyspace.databases = [0: keys]
        let file = try DumpFile(), log = ProgressLog()
        let report = try await server.connect().dump(to: file, progress: log.handler)
        #expect(report.items == 2500)
        #expect(Set(try file.lines).count == 2502)
        #expect(log.all.last == DumpProgress(current: "Keys", completedObjects: 2500, totalObjects: 2500, bytes: report.bytes))
        #expect(zip(log.all, log.all.dropFirst()).allSatisfy { $0.completedObjects <= $1.completedObjects && $0.bytes <= $1.bytes })
        #expect(server.connectionCount == 1)
    }

    @Test func `An empty database is a dump without keys`() async throws {
        let file = try DumpFile()
        let server = try await FakeRedis()
        let report = try await server.connect().dump(to: file)
        #expect(report.items == 0)
        #expect(try file.lines.count == 2)
    }

    // MARK: Changes in the middle

    @Test func `Leaves out the keys that disappear meanwhile`() async throws {
        let server = try await FakeRedis()
        for name in ["a", "b", "c"] { server.keyspace.put(name, .string(bytes(name))) }
        let session = try await server.connect()
        server.on("MULTI", after: 1, .interference { $0["b"] = nil })
        let file = try DumpFile()
        let report = try await session.dump(to: file)
        #expect(report.items == 2)
        #expect(report.warnings == [snapshotWarning], "it is the usual, not a failure")
    }

    /// Another client replaces the key between one question and the next one. Its value must not get the expiration of the old one.
    @Test(arguments: ["TYPE", "PEXPIRETIME", "DUMP"])
    func `The value and the expiration of a key are of the same moment`(command: String) async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(bytes("old")), ttl: 60_000)
        let session = try await server.connect()
        // The first one is a question about what the server can do.
        server.on(command, after: command == "TYPE" ? 0 : 1, .interference { $0["k"] = .init(value: .list([bytes("new")])) })
        let file = try DumpFile()
        _ = try await session.dump(to: file)
        let payload = Keyspace.serialized(.init(value: .list([bytes("new")])), server.setup)
        #expect(try file.lines[1] == DumpFile.line(key: bytes("k"), type: "list", value: payload))
    }

    // MARK: Servers and users that cannot do everything

    @Test func `Works without transactions, and says so`() async throws {
        let server = try await FakeRedis(.init(missing: ["MULTI", "EXEC"]))
        let sample = Keyspace.sample()
        server.keyspace.databases = [0: sample]
        let file = try DumpFile()
        let report = try await server.connect().dump(to: file)
        #expect(report.items == sample.count)
        #expect(report.warnings == [snapshotWarning, "The server has no transactions, so a key that changed while it was read may have an expiration from another moment."])
        let target = try await FakeRedis()
        _ = try await target.connect().restore(file)
        #expect(target.keyspace.databases == server.keyspace.databases)
    }

    @Test func `Without transactions, a key that appears after its expiration was read is left for another dump`() async throws {
        let server = try await FakeRedis(.init(missing: ["MULTI"]))
        for name in ["a", "b"] { server.keyspace.put(name, .string(Data(repeating: 1, count: 100_000)), ttl: 60_000) }
        let session = try await server.connect()
        server.on("PEXPIRETIME", after: 1, .raw(bytes(":-2\r\n")))
        let file = try DumpFile()
        #expect(try await session.dump(to: file).items == 0)
        #expect(try file.lines.count == 2)
    }

    @Test func `Uses the clock of this Mac when the user may not ask for the one of the server`() async throws {
        let server = try await FakeRedis(.init(version: "6.2.0", forbidden: ["TIME", "MEMORY", "DBSIZE"]))
        server.keyspace.put("k", .string(bytes("v")), ttl: 60_000)
        let expiration = try #require(server.keyspace["k"]?.expiresAt)
        let file = try DumpFile(), log = ProgressLog()
        let report = try await server.connect().dump(to: file, progress: log.handler)
        #expect(report.warnings == [snapshotWarning, "The server does not tell its time, so expirations follow the clock of this Mac."])
        #expect(log.all.allSatisfy { $0.totalObjects == nil })
        let target = try await FakeRedis()
        _ = try await target.connect().restore(file)
        #expect(abs(try #require(target.keyspace["k"]?.expiresAt) - expiration) < 1000)
    }

    @Test(arguments: [Set<String>(), ["MULTI"]])
    func `Counts the keys that this user cannot read`(missing: Set<String>) async throws {
        let server = try await FakeRedis(.init(missing: missing, forbiddenPrefix: "secret"))
        for name in ["a", "secret:1", "secret:2", "z"] { server.keyspace.put(name, .string(bytes(name))) }
        let file = try DumpFile()
        let report = try await server.connect().dump(to: file)
        #expect(report.items == 2)
        #expect(report.warnings.contains("2 keys could not be read and are not in the dump. The server said: No permissions to access a key."))
        let inspection = try await RedisDumpFile.inspect(DumpReader(file.descriptor))
        #expect(inspection.warnings == ["2 keys could not be read when the dump was made, and are not in it."])
    }

    @Test func `A node of a cluster has only its keys`() async throws {
        let server = try await FakeRedis(.init(mode: "cluster"))
        let file = try DumpFile()
        let report = try await server.connect().dump(to: file)
        #expect(report.warnings == [snapshotWarning, "This server is one node of a cluster. The dump does not have the keys of the other nodes."])
        #expect(try file.lines[0].contains(#""clusterNode":true"#))
    }

    /// `DUMP` leaves them out, and nothing in its reply says so.
    @Test func `KeyDB does not give the expirations of members`() async throws {
        let server = try await FakeRedis(.init(version: "6.3.4", extraInfo: "executable:/usr/local/bin/keydb-server\r\n"))
        server.keyspace.put("sessions", .set([bytes("ana")]))
        let warning = "KeyDB does not give the expirations of single members (EXPIREMEMBER) with the value of a key. The dump does not have them, "
            + "and after a restore those members never expire."
        let file = try DumpFile()
        #expect(try await server.connect().dump(to: file).warnings == [snapshotWarning, warning])
        #expect(try await RedisDumpFile.inspect(DumpReader(file.descriptor)).warnings == [warning])
    }

    @Test func `Explains that it needs DUMP`() async throws {
        for setup in [FakeRedis.Setup(missing: ["DUMP"]), .init(forbidden: ["DUMP"])] {
            let server = try await FakeRedis(setup)
            let error = await failure { try await server.connect().dump(to: DumpFile()) }
            #expect(error?.isUnsupported == true)
            #expect(error?.message.hasPrefix("This server, or this user, cannot run DUMP") == true)
        }
        let server = try await FakeRedis(.init(forbidden: ["SCAN"]))
        #expect(await failure { try await server.connect().dump(to: DumpFile()) }?.serverError?.code == "NOPERM")
    }

    // MARK: What it refuses

    @Test(arguments: [
        DumpRequest(format: .redisKeys, content: .structureOnly), DumpRequest(format: .redisKeys, content: .dataOnly),
        DumpRequest(format: .redisKeys, objects: [ObjectRef(name: "users")]), DumpRequest(format: .redisKeys, objects: []),
        DumpRequest(format: .sql), DumpRequest(format: .postgresCustom), DumpRequest(format: .mongoArchive),
    ])
    func `Refuses what Redis does not have`(request: DumpRequest) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.clearLog()
        let file = try DumpFile()
        #expect(await failure { try await session.dump(request, to: file) }?.isUnsupported == true)
        #expect(server.log.isEmpty)
        #expect(try file.content.isEmpty)
    }

    @Test(arguments: ["MULTI", "WATCH k"])
    func `Does not get into an open transaction`(command: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        _ = try await session.run(command)
        #expect(await failure { try await session.dump(to: DumpFile()) }?.isUnsupported == true)
    }

    // MARK: Failures

    /// A dump that did not finish has no final line, so nobody can take it for a whole one (DMP-4).
    private func expectIncomplete(_ file: DumpFile) async throws {
        try DumpWriter(file.descriptor).flush()
        #expect(await failure { try await RedisDumpFile.inspect(DumpReader(file.descriptor)) }?.isFile == true)
    }

    @Test func `Cancelling stops it and leaves no complete file`() async throws {
        let server = try await FakeRedis()
        for number in 0..<1200 { server.keyspace.put("k\(number)", .string(bytes("v"))) }
        let session = try await server.connect()
        server.on("SCAN", after: 1, .silence)
        for isFromOutside in [true, false] {
            server.clearLog()
            let file = try DumpFile()
            let task = Task { try await session.dump(to: file) }
            try await server.waitFor("SCAN", times: isFromOutside ? 2 : 1)
            if isFromOutside { await session.cancel() } else { task.cancel() }
            #expect(await failure { try await task.value } == .cancelled)
            #expect(await session.isAlive == false)
            try await expectIncomplete(file)
        }
    }

    @Test(arguments: ["SCAN", "EXEC", "MEMORY"])
    func `Losing the connection fails it, and it never goes on through another one`(command: String) async throws {
        let server = try await FakeRedis()
        for number in 0..<1200 { server.keyspace.put("k\(number)", .string(bytes("v"))) }
        let session = try await server.connect()
        server.on(command, after: 1, .hangUp(after: Data()))
        let file = try DumpFile()
        #expect(await failure { try await session.dump(to: file) }?.isConnection == true)
        #expect(server.connectionCount == 1)
        try await expectIncomplete(file)
    }

    @Test func `A disk that takes nothing stops it`() async throws {
        let server = try await FakeRedis()
        for number in 0..<10 { server.keyspace.put("k\(number)", .string(Data(repeating: 1, count: 100_000))) }
        let session = try await server.connect()
        let file = try FileDescriptor.open("/dev/null", .readOnly)
        defer { try? file.close() }
        #expect(await failure { try await session.dump(DumpRequest(format: .redisKeys), to: DumpWriter(file)) { _ in } }?.isFile == true)
        #expect(await session.isAlive == false)
    }

    @Test func `A server that stops answering does not hold it for ever`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(bytes("v")))
        let session = try await server.connect()
        await session.limitStalls(to: .milliseconds(300))
        server.on("EXEC", after: 1, .parts([bytes("*3\r\n+string\r\n:-1\r\n$100000\r\nabc")]))
        #expect(await failure { try await session.dump(to: DumpFile()) } == .timeout("The server stopped answering."))
    }

    @Test func `A scan without an end stops`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        await session.limitStalls(to: .seconds(5), idlePages: 50)
        for reply in ["*2\r\n$1\r\n7\r\n*0\r\n", "*2\r\n$1\r\n7\r\n*1\r\n$1\r\nk\r\n"] {
            server.on("SCAN", reply: reply)
            #expect(await failure { try await session.dump(to: DumpFile()) }?.message == "The server never finishes listing its keys, so they cannot be copied.")
        }
        #expect(server.names.count { $0 == "SCAN" } == 101)
    }

    /// Replies that no server should send, in the place of the ones about a key.
    @Test(arguments: [
        "*0\r\n", "*-1\r\n", "+OK\r\n", ":1\r\n", "*3\r\n+string\r\n+soon\r\n$1\r\na\r\n", "*3\r\n+string\r\n:-1\r\n:5\r\n", "*3\r\n+string\r\n:-1\r\n*1\r\n:5\r\n",
        "*4\r\n+string\r\n:-1\r\n$1\r\na\r\n$1\r\nb\r\n", "*3\r\n+string\r\n:-1\r\n$70000\r\n\(String(repeating: "a", count: 70_001))\r\n", "$1\r\na\r\n", "?\r\n",
        "*3\r\n+string\r\n:-1\r\n$999999999999999999\r\n",
    ])
    func `Nonsense fails it`(reply: String) async throws {
        let server = try await FakeRedis()
        server.keyspace.put("k", .string(bytes("v")))
        let session = try await server.connect()
        await session.limitStalls(to: .milliseconds(300))
        server.on("EXEC", after: 1, .raw(bytes(reply)))
        let file = try DumpFile()
        let error = await failure { try await session.dump(to: file) }
        #expect(error?.isProtocolViolation == true || error?.isTimeout == true)
        try await expectIncomplete(file)
    }
}

extension RedisSession {
    func limitStalls(to limit: Duration, idlePages: Int = 100) { (stallLimit, maximumIdlePages) = (limit, idlePages) }
}

@Suite("Redis: keys that a scan repeats")
struct RecentKeysTests {
    @Test func `Remembers the latest keys and forgets the rest`() {
        var keys = RecentKeys(capacity: 100)
        for number in 0..<1000 {
            let isNew = keys.insert(bytes("\(number)")), isNewAgain = keys.insert(bytes("\(number)"))
            let isOldNew = number >= 100 && keys.insert(bytes("\(number - 100)"))
            #expect(isNew && !isNewAgain && !isOldNew, "\(number)")
        }
        let isFirstNew = keys.insert(bytes("0"))
        #expect(isFirstNew)
    }
}
