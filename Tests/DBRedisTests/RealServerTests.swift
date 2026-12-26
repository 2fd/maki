import DBCore
import DBRedis
import Foundation
import Testing

private let serverURL = ProcessInfo.processInfo.environment["MAKISQL_TEST_REDIS_URL"].flatMap { $0.isEmpty ? nil : $0 }

/// Runs against the server in `MAKISQL_TEST_REDIS_URL`. Every key it creates starts with a random prefix and is deleted at the end.
@Suite("Redis: real server", .enabled(if: serverURL != nil, "Set MAKISQL_TEST_REDIS_URL to run these tests."), .serialized, .timeLimit(.minutes(1)))
struct RealServerTests {
    private func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), password: String? = nil) async throws -> RedisSession {
        var config = try ConnectionStringParser.parse(try #require(serverURL)).config
        if let password { config.password = password }
        return try await RedisSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: config.primaryHost?.host ?? "",
                                              connectTimeout: .seconds(10))
    }

    /// Runs the test with a session and a prefix for its keys, and deletes them whatever happens.
    private func withKeys(_ test: (RedisSession, String) async throws -> Void) async throws {
        let session = try await connect()
        let prefix = "dbq-test-\(UUID().uuidString.lowercased()):"
        let result: Result<Void, any Error>
        do { result = .success(try await test(session, prefix)) } catch { result = .failure(error) }
        let cleaner = try await connect()
        var cursor: String?
        repeat {
            let page = try await cleaner.scanKeys(pattern: prefix + "*", cursor: cursor, limit: 1000)
            try await cleaner.mutate(.delete(keys: page.keys.map(\.rawKey)))
            cursor = page.nextCursor
        } while cursor != nil
        await cleaner.close()
        await session.close()
        try result.get()
    }

    @Test func `Connects and knows the server`() async throws {
        let session = try await connect()
        #expect(await !session.serverInfo.product.isEmpty)
        #expect(await !session.serverInfo.version.isEmpty)
        try await session.ping()
        #expect(try await !session.listDatabases().isEmpty)
        await session.close()
    }

    @Test func `Rejects a wrong password`() async throws {
        // A server without a password accepts any.
        guard try ConnectionStringParser.parse(try #require(serverURL)).config.password != nil else { return }
        #expect(await failure { try await connect(password: "wrong-\(UUID())") }?.isAuthentication == true)
    }

    @Test func `Lays out every type`() async throws {
        try await withKeys { session, prefix in
            _ = try await session.execute("""
                SET \(prefix)s hello EX 1000
                HSET \(prefix)h f1 v1 f2 v2
                RPUSH \(prefix)l a b c
                SADD \(prefix)set only
                ZADD \(prefix)z 1 one 2.5 two
                XADD \(prefix)x 1-0 name Ana
                """, options: ExecuteOptions())
            #expect(try await session.run("HGETALL \(prefix)h").texts == [["f1", "v1"], ["f2", "v2"]])
            #expect(try await session.run("LRANGE \(prefix)l 0 -1", rows: 2).texts == [["a"], ["b"]])
            #expect(try await session.run("ZRANGE \(prefix)z 0 -1 WITHSCORES").rows == [[.text("one"), .decimal("1")], [.text("two"), .decimal("2.5")]])
            #expect(try await session.run("XRANGE \(prefix)x - +").texts == [["1-0", #"{"name":"Ana"}"#]])
            #expect(try await session.run("SMEMBERS \(prefix)set").texts == [["only"]])
            #expect(try await session.run("TYPE \(prefix)s").texts == [["string"]])
            #expect(try await session.run("INFO server").names == ["section", "field", "value"])

            for (key, columns) in [("s", ["value"]), ("h", ["field", "value"]), ("l", ["index", "value"]), ("set", ["member"]),
                                   ("z", ["member", "score"]), ("x", ["id", "fields"])] {
                let detail = try #require(try await session.readKey(bytes(prefix + key), limit: 100))
                #expect(detail.content.names == columns)
                #expect(detail.info.type != .other)
            }
        }
    }

    @Test func `Browses and edits`() async throws {
        try await withKeys { session, prefix in
            let key = bytes(prefix + "a"), hash = bytes(prefix + "h")
            _ = try await session.execute("SET \(prefix)a old EX 1000\nSET \(prefix)b other\nHSET \(prefix)h f 1", options: ExecuteOptions())
            let page = try await session.scanKeys(pattern: prefix + "*", cursor: nil, limit: 1000)
            if page.nextCursor == nil { #expect(Set(page.keys.map(\.name)) == [prefix + "a", prefix + "b", prefix + "h"]) }

            let value = Data([0x00, 0xFF, 0x0D, 0x0A])
            try await session.mutate(.setString(key: key, value: value))
            let detail = try #require(try await session.readKey(key, limit: 10))
            #expect(detail.content.rows == [[.bytes(value)]])
            #expect(detail.info.ttl.map { $0 > .seconds(900) } == true)
            try await session.mutate(.setTTL(key: key, ttl: nil))
            #expect(try await session.readKey(key, limit: 10)?.info.ttl == nil)
            #expect(await failure { try await session.mutate(.rename(key: key, to: bytes(prefix + "b"))) }?.isConflict == true)
            try await session.mutate(.rename(key: key, to: bytes(prefix + "c")))
            #expect(try await session.readKey(key, limit: 10) == nil)
            try await session.mutate(.setHashField(key: hash, field: bytes("f"), value: bytes("2")))
            #expect(try await session.readKey(hash, limit: 10)?.content.texts == [["f", "2"]])
            try await session.mutate(.deleteHashField(key: hash, field: bytes("f")))
            #expect(try await session.readKey(hash, limit: 10) == nil)
        }
    }

    @Test func `Reports errors and cancels`() async throws {
        try await withKeys { session, prefix in
            _ = try await session.run("SET \(prefix)k v")
            #expect(await failure { try await session.run("LPUSH \(prefix)k x") }?.serverError?.code == "WRONGTYPE")
            #expect(await failure { try await session.run("NOSUCHCOMMAND a") }?.serverError != nil)
            let running = Task { try await session.run("BLPOP \(prefix)q 30") }
            try await Task.sleep(for: .milliseconds(500))
            await session.cancel()
            #expect(await failure { try await running.value } == .cancelled)
            #expect(try await session.run("GET \(prefix)k").texts == [["v"]])
        }
    }

    @Test func `Read-only sessions read and nothing else`() async throws {
        try await withKeys { session, prefix in
            _ = try await session.run("SET \(prefix)k v")
            let reader = try await connect(.agent(readOnly: true))
            #expect(try await reader.run("GET \(prefix)k").texts == [["v"]])
            #expect(try await reader.run("OBJECT ENCODING \(prefix)k").rows.count == 1)
            #expect(await failure { try await reader.run("DEL \(prefix)k") }?.isUnsupported == true)
            #expect(await failure { try await reader.mutate(.delete(keys: [bytes(prefix + "k")])) }?.isUnsupported == true)
            #expect(try await session.run("GET \(prefix)k").texts == [["v"]])
            await reader.close()
        }
    }

    /// Every key of the database goes to the file. Only the ones of this test are deleted and come back.
    @Test func `Dumps and restores`() async throws {
        try await withKeys { session, prefix in
            _ = try await session.execute("""
                SET \(prefix)s hello EX 1000
                HSET \(prefix)h f1 v1 f2 v2
                RPUSH \(prefix)l a b c
                SADD \(prefix)set only
                ZADD \(prefix)z 1 one 2.5 two
                XADD \(prefix)x 1-0 name Ana
                """, options: ExecuteOptions())
            let keys = ["s", "h", "l", "set", "z", "x"].map { bytes(prefix + $0) }
            var before: [KeyDetail?] = []
            for key in keys { before.append(try await session.readKey(key, limit: 100)) }
            let expiration = try await session.run("PTTL \(prefix)s")

            let file = try DumpFile(), dumper = try await connect(.interactive(readOnly: true))
            let dumped = try await dumper.dump(to: file)
            await dumper.close()
            #expect(try #require(dumped.items) >= keys.count)
            try await session.mutate(.delete(keys: keys))

            // Without the keys of others, which a restore could bring back or replace.
            let ours = try file.lines.filter { line in keys.contains { line.hasPrefix(#"{"key":"\#($0.base64EncodedString())""#) } }
            #expect(ours.count == keys.count)
            let part = try DumpFile.sealed([try file.lines[0]] + ours)
            #expect(try await session.restore(part) == DumpReport(objects: 0, items: keys.count, bytes: Int64(try part.content.count)))
            #expect(try await session.restore(part).items == 0, "all of them exist now")
            #expect(try await session.restore(part, replacing: true).items == keys.count)
            for (key, before) in zip(keys, before) {
                let after = try await session.readKey(key, limit: 100)
                #expect(after?.content.rows == before?.content.rows)
                #expect(after?.info.type == before?.info.type)
            }
            guard case .int(let old) = expiration.rows[0][0], case .int(let new) = try await session.run("PTTL \(prefix)s").rows[0][0] else { return }
            #expect((0...10_000).contains(old - new))
        }
    }
}
