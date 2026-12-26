import DBCore
import DBMemcached
import Foundation
import Testing

private let serverURL = ProcessInfo.processInfo.environment["MAKISQL_TEST_MEMCACHED_URL"]

/// Runs against `MAKISQL_TEST_MEMCACHED_URL`. Only touches keys with its own random prefix, and deletes them.
@Suite(.enabled(if: serverURL != nil, "MAKISQL_TEST_MEMCACHED_URL is not set"), .timeLimit(.minutes(1))) struct RealServerTests {
    private func open(_ purpose: SessionPurpose = .interactive(readOnly: false)) async throws -> MemcachedSession {
        let config = try ConnectionStringParser.parse(try #require(serverURL)).config
        return try await MemcachedSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: config.primaryHost?.host ?? "",
                                                  connectTimeout: .seconds(10))
    }

    /// Gives a prefix to `body` and deletes the keys that it returns names for.
    private func withKeys(_ names: [String], _ body: (MemcachedSession, [String: String]) async throws -> Void) async throws {
        let session = try await open()
        let prefix = "dbtest:\(UUID().uuidString.lowercased()):"
        let keys = Dictionary(uniqueKeysWithValues: names.map { ($0, prefix + $0) })
        let result: Result<Void, any Error>
        do { result = .success(try await body(session, keys)) } catch { result = .failure(error) }
        try await session.mutate(.delete(keys: keys.values.map { Data($0.utf8) }))
        await session.close()
        try result.get()
    }

    @Test func connects() async throws {
        let session = try await open()
        #expect(await session.serverInfo.version.contains("."))
        try await session.ping()
        let stats = try await session.run("stats").rows
        #expect(stats.contains { $0[0] == .text("version") } && stats.contains { $0[0] == .text("time") })
    }

    @Test func storesEveryKindOfValue() async throws {
        try await withKeys(["text", "bytes", "empty", "number"]) { (session, keys) async throws in
            #expect(try await session.run("set \(keys["text"]!) 42 0 \"\\xc3\\xb1\\r\\nEND\\r\\n\"").commandTag == "STORED")
            #expect(try await session.run("get \(keys["text"]!)").rows == [[.text(keys["text"]!), .text("ñ\r\nEND\r\n"), .int(42)]])
            #expect(try await session.run("set \(keys["bytes"]!) 0 0 \"\\xff\\x00\"").commandTag == "STORED")
            #expect(try await session.readKey(Data(keys["bytes"]!.utf8), limit: 1)?.content.rows == [[.bytes(Data([0xFF, 0x00]))]])
            #expect(try await session.run("set \(keys["empty"]!) 0 0 \"\"").commandTag == "STORED")
            #expect(try await session.run("gets \(keys["empty"]!)").rows.first?[1] == .text(""))
            #expect(try await session.run("add \(keys["number"]!) 0 0 \"41\"").commandTag == "STORED")
            #expect(try await session.run("add \(keys["number"]!) 0 0 \"1\"").commandTag == "NOT_STORED")
            #expect(try await session.run("incr \(keys["number"]!) 1").rows == [[.int(42)]])
        }
    }

    @Test func listsKeysWhenTheServerAllowsIt() async throws {
        try await withKeys(["a", "b"]) { (session, keys) async throws in
            _ = try await session.run("set \(keys["a"]!) 0 300 \"1\"")
            _ = try await session.run("set \(keys["b"]!) 0 0 \"1\"")
            do {
                let page = try await session.scanKeys(pattern: keys["a"]!.dropLast() + "*", cursor: nil, limit: 100)
                #expect(Set(page.keys.map(\.name)) == Set(keys.values))
                let ttl = try #require(page.keys.first { $0.name == keys["a"] }?.ttl)
                #expect(ttl > .seconds(290) && ttl <= .seconds(301))
            } catch DBError.unsupported {
                // Managed servers may forbid it.
            }
            #expect(try await session.scanKeys(pattern: keys["a"], cursor: nil, limit: 100).keys.map(\.name) == [keys["a"]!])
            // The connection that a cut list closes is replaced.
            if let cut = try? await session.run("lru_crawler metadump all", limit: 1) {
                #expect(cut.rows.count == 1 && cut.isTruncated)
                #expect(try await session.run("get \(keys["a"]!)").rows.count == 1)
            }
        }
    }

    @Test func edits() async throws {
        try await withKeys(["a"]) { (session, keys) async throws in
            let key = Data(keys["a"]!.utf8)
            let other = try await open()
            _ = try await session.run("set \(keys["a"]!) 7 500 \"1\"")
            _ = try await session.readKey(key, limit: 1)
            try await session.mutate(.setString(key: key, value: Data("2".utf8)))
            let detail = try #require(try await session.readKey(key, limit: 1))
            #expect(detail.content.rows == [[.text("2")]] && detail.attributes["flags"] == "7")
            if detail.attributes["ttl"] == nil { #expect(try #require(detail.info.ttl) > .seconds(490)) }
            try await other.mutate(.setString(key: key, value: Data("3".utf8)))
            #expect(await failure { try await session.mutate(.setString(key: key, value: Data("4".utf8))) }?.kind == "conflict")
            try await session.mutate(.setTTL(key: key, ttl: .seconds(40 * 86_400)))
            if let ttl = try await session.readKey(key, limit: 1)?.info.ttl { #expect(ttl > .seconds(39 * 86_400) && ttl < .seconds(41 * 86_400)) }
            try await session.mutate(.delete(keys: [key]))
            #expect(try await session.readKey(key, limit: 1) == nil)
        }
    }

    @Test func cancels() async throws {
        let session = try await open()
        let running = Task { await failure { for _ in 0..<1_000_000 { _ = try await session.run("stats") } } }
        try await Task.sleep(for: .milliseconds(100))
        running.cancel()
        #expect(await running.value == .cancelled)
        try await session.ping()
    }

    @Test func readOnlySessionsOnlyRead() async throws {
        try await withKeys(["a"]) { (session, keys) async throws in
            _ = try await session.run("set \(keys["a"]!) 0 0 \"1\"")
            let reader = try await open(.agent(readOnly: true))
            for command in ["set \(keys["a"]!) 0 0 \"2\"", "delete \(keys["a"]!)", "touch \(keys["a"]!) 1", "mg \(keys["a"]!) T1", "flush_all"] {
                #expect(await failure { try await reader.run(command) }?.kind == "unsupported")
            }
            #expect(try await reader.run("get \(keys["a"]!)").rows.first?[1] == .text("1"))
        }
    }

    @Test func reportsErrors() async throws {
        try await withKeys(["a"]) { (session, keys) async throws in
            _ = try await session.run("set \(keys["a"]!) 0 0 \"x\"")
            let error = await failure { try await session.run("incr \(keys["a"]!) 1") }
            #expect(error == .server(ServerError(message: "cannot increment or decrement non-numeric value", code: "CLIENT_ERROR")))
            #expect(try await session.run("get \(keys["a"]!)").rows.count == 1)
        }
    }
}
