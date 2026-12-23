import DBCore
import DBDemo
import Foundation
import Testing

@Suite("Demo keys", .timeLimit(.minutes(1)))
struct KeyValueTests {
    private func names(_ session: any KeyValueSession, _ pattern: String?) async throws -> [String] {
        try await session.scanKeys(pattern: pattern, cursor: nil, limit: 10_000).keys.map(\.name)
    }

    private func key(_ name: String) -> Data { Data(name.utf8) }

    @Test(arguments: [Engine.redis, .memcached])
    func scansInPages(engine: Engine) async throws {
        let session = try await openKeys(engine), all = try await names(session, nil)
        #expect(all.count > 100 && Set(all).count == all.count)
        var paged: [String] = [], cursor: String?
        repeat {
            let page = try await session.scanKeys(pattern: "*", cursor: cursor, limit: 17)
            #expect(page.keys.count <= 17 && !page.keys.isEmpty)
            paged += page.keys.map(\.name)
            cursor = page.nextCursor
            // Deleting what was already seen must not hide other keys.
            if paged.count == 34, let first = page.keys.first { try await session.mutate(.delete(keys: [first.rawKey])) }
        } while cursor != nil
        #expect(paged == all)
        #expect(serverCode(await failure { _ = try await session.scanKeys(pattern: nil, cursor: "%%", limit: 5) }) == "ERR")
        #expect(try await session.scanKeys(pattern: nil, cursor: nil, limit: 0).keys.count == 1)
    }

    @Test func globPatterns() async throws {
        let session = try await openKeys(.redis)
        for (number, name) in ["g:a1", "g:b2", "g:c*", "g:c3", "g:[x]"].enumerated() {
            try await session.mutate(.rename(key: key("cache:product:\(number + 1)"), to: key(name)))
        }
        #expect(try await names(session, "g:?[0-9]") == ["g:a1", "g:b2", "g:c3"])
        #expect(try await names(session, "g:[^ab]*") == ["g:[x]", "g:c*", "g:c3"])
        #expect(try await names(session, #"g:c\*"#) == ["g:c*"])
        #expect(try await names(session, "g:[x") == [])
        #expect(try await names(session, "*:profile").count == 40)
        #expect(try await names(session, "") == [])
        #expect(try await names(session, String(repeating: "*a", count: 20_000) + "[") == [])
    }

    @Test func readsEveryType() async throws {
        let session = try await openKeys(.redis)
        let expected: [(String, KeyType, [String])] = [
            ("counter:orders", .string, ["value"]), ("feature:flags", .hash, ["field", "value"]), ("queue:emails", .list, ["index", "value"]),
            ("online:users", .set, ["member"]), ("leaderboard:weekly", .sortedSet, ["member", "score"]), ("events:orders", .stream, ["id", "fields"]),
        ]
        for (name, type, columns) in expected {
            let detail = try #require(try await session.readKey(key(name), limit: 1_000))
            #expect(detail.info.type == type && detail.content.columns.map(\.name) == columns && !detail.content.rows.isEmpty)
            #expect(detail.totalCount == nil && detail.info.sizeBytes ?? 0 > 0)
        }
        let cut = try #require(try await session.readKey(key("queue:emails"), limit: 50))
        #expect(cut.content.rows.count == 50 && cut.content.isTruncated && cut.totalCount == 640)
        #expect(try await session.readKey(key("nope"), limit: 10) == nil)
        let sessionKey = try #require(try await session.scanKeys(pattern: "session:*", cursor: nil, limit: 1).keys.first)
        #expect(sessionKey.ttl != nil)
    }

    @Test func keysThatAreNotText() async throws {
        let session = try await openKeys(.redis)
        let binary = try #require(try await session.scanKeys(pattern: "tmp:*", cursor: nil, limit: 5).keys.first)
        #expect(binary.name == #"tmp:\xff\x00\x9c"# && binary.rawKey.count == 7)
        let value = try #require(try await session.readKey(binary.rawKey, limit: 10)?.content.rows.first?.first)
        guard case .bytes = value else { Issue.record("expected bytes, got \(value)"); return }
    }

    @Test func changesRedisKeys() async throws {
        let session = try await openKeys(.redis)
        let cached = try #require(try await session.scanKeys(pattern: "cache:product:1", cursor: nil, limit: 1).keys.first)
        try await session.mutate(.setString(key: cached.rawKey, value: Data("new".utf8)))
        let changed = try #require(try await session.readKey(cached.rawKey, limit: 1))
        #expect(changed.content.rows == [[.text("new")]] && changed.info.ttl == cached.ttl)

        try await session.mutate(.setTTL(key: cached.rawKey, ttl: nil))
        #expect(try await session.readKey(cached.rawKey, limit: 1)?.info.ttl == nil)
        try await session.mutate(.setTTL(key: cached.rawKey, ttl: .seconds(90)))
        #expect(try await session.readKey(cached.rawKey, limit: 1)?.info.ttl == .seconds(90))

        try await session.mutate(.rename(key: cached.rawKey, to: key("renamed")))
        #expect(try await session.readKey(cached.rawKey, limit: 1) == nil)
        #expect(await failure { try await session.mutate(.rename(key: key("renamed"), to: key("counter:orders"))) }?.isConflict == true)
        #expect(await failure { try await session.mutate(.rename(key: key("nope"), to: key("x"))) }?.isConflict == true)
        #expect(await failure { try await session.mutate(.setTTL(key: key("nope"), ttl: nil)) }?.isConflict == true)

        try await session.mutate(.delete(keys: [key("renamed"), key("nope")]))
        #expect(try await session.readKey(key("renamed"), limit: 1) == nil)
    }

    @Test func changesHashFields() async throws {
        let session = try await openKeys(.redis), flags = key("feature:flags")
        try await session.mutate(.setHashField(key: flags, field: key("dark-mode"), value: key("0")))
        try await session.mutate(.setHashField(key: flags, field: key("beta"), value: key("1")))
        let fields = try #require(try await session.readKey(flags, limit: 100)).content.rows
        #expect(fields == [[.text("new-checkout"), .text("1")], [.text("dark-mode"), .text("0")], [.text("gift-cards"), .text("0")], [.text("beta"), .text("1")]])
        #expect(await failure { try await session.mutate(.deleteHashField(key: flags, field: key("nope"))) }?.isConflict == true)
        for name in ["new-checkout", "dark-mode", "gift-cards", "beta"] { try await session.mutate(.deleteHashField(key: flags, field: key(name))) }
        #expect(try await session.readKey(flags, limit: 100) == nil)
        #expect(serverCode(await failure { try await session.mutate(.setHashField(key: key("queue:emails"), field: key("a"), value: key("b"))) }) == "WRONGTYPE")
    }

    /// As in Redis, where writing an expired key again would bring it back for ever.
    @Test func redisOnlyChangesKeysThatExist() async throws {
        let session = try await openKeys(.redis), flags = key("feature:flags"), missing = key("nope")
        #expect(await failure { try await session.mutate(.setString(key: missing, value: key("1"))) }?.isConflict == true)
        #expect(await failure { try await session.mutate(.setHashField(key: missing, field: key("a"), value: key("1"))) }?.isConflict == true)
        #expect(await failure { try await session.mutate(.setString(key: flags, value: key("1"))) }?.isConflict == true)
        #expect(try await session.readKey(missing, limit: 1) == nil)
        #expect(try await session.readKey(flags, limit: 1)?.info.type == .hash)
    }

    @Test func memcachedStoresNewKeys() async throws {
        let session = try await openKeys(.memcached)
        try await session.mutate(.setString(key: key("new"), value: key("1")))
        #expect(try await session.readKey(key("new"), limit: 1)?.content.rows == [[.text("1")]])
    }

    /// The window reads one field again before it saves it.
    @Test func readsOneHashField() async throws {
        let session = try await openKeys(.redis)
        func field(_ command: String) async throws -> DBValue? { try await session.execute(command, options: ExecuteOptions(rowLimit: 1)).first?.rows.first?.first }
        #expect(try await field("HGET feature:flags gift-cards") == .text("0"))
        #expect(try await field(#"hget "feature:flags" "dark\x2dmode""#) == .text("1"))
        #expect(try await field("HGET feature:flags nope") == .null)
        #expect(try await field("HGET nope nope") == .null)
        #expect(serverCode(await failure { _ = try await field("HGET counter:orders a") }) == "WRONGTYPE")
        #expect(serverCode(await failure { _ = try await field("HGET feature:flags") }) == "ERR")
        #expect(await failure { _ = try await field(#"HGET feature:flags "a"#) }?.isSyntax == true)
    }

    @Test func memcachedHasFewerFeatures() async throws {
        let session = try await openKeys(.memcached)
        #expect(await session.currentDatabase == nil)
        #expect(try await session.listDatabases().isEmpty)
        #expect(await failure { try await session.useDatabase("1") }?.isUnsupported == true)
        let detail = try #require(try await session.readKey(key("product:1"), limit: 1))
        #expect(detail.info.type == .string && detail.attributes["flags"] != nil && detail.attributes["cas"] != nil)
        #expect(await failure { try await session.mutate(.rename(key: key("product:1"), to: key("x"))) }?.isUnsupported == true)
        #expect(await failure { try await session.mutate(.setHashField(key: key("h"), field: key("f"), value: key("v"))) }?.isUnsupported == true)
        #expect(try await session.execute("get product:1", options: ExecuteOptions()).first?.rows == detail.content.rows)
    }

    @Test func redisDatabases() async throws {
        let session = try await openKeys(.redis)
        #expect(try await session.listDatabases() == (0..<16).map(String.init))
        try await session.useDatabase("3")
        #expect(try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) == KeyPage(keys: [], nextCursor: nil))
        #expect(serverCode(await failure { try await session.useDatabase("16") }) == "ERR")
        #expect(await session.currentDatabase == "3")
    }

    @Test func console() async throws {
        let session = try await openKeys(.redis)
        let results = try await session.execute("PING\n\nGET counter:orders\nHGETALL feature:flags\nTTL nope\nTYPE queue:emails\nGET nope\nINFO\n", options: ExecuteOptions())
        #expect(results.map(\.rows.first) == [[.text("PONG")], [.text("10420")], [.text("new-checkout"), .text("1")], [.int(-2)], [.text("list")], [.null], [.text("OK")]])
        #expect(results.last?.notices.isEmpty == false)
        #expect(serverCode(await failure { _ = try await session.execute("GET feature:flags", options: ExecuteOptions()) }) == "WRONGTYPE")
        #expect(serverCode(await failure { _ = try await session.execute("GET", options: ExecuteOptions()) }) == "ERR")
        let list = try #require(try await session.execute("LRANGE queue:emails 0 -1", options: ExecuteOptions(rowLimit: 10)).first)
        #expect(list.rows.count == 10 && list.isTruncated)
        #expect(try await session.execute("FLUSHALL", options: ExecuteOptions()).first?.notices.isEmpty == false)
        #expect(try await names(session, nil).count > 100)
    }

    @Test func readOnlySessionsRefuseChanges() async throws {
        let session = try await openKeys(.redis, readOnly: true)
        #expect(await failure { try await session.mutate(.delete(keys: [key("counter:orders")])) }?.isUnsupported == true)
        #expect(await failure { _ = try await session.execute("DEL counter:orders", options: ExecuteOptions()) }?.isUnsupported == true)
        #expect(await failure { _ = try await session.execute("PING\nPING", options: ExecuteOptions()) }?.isUnsupported == true)
        #expect(try await session.execute("GET counter:orders", options: ExecuteOptions()).count == 1)
    }

    @Test func tablesAreNotSupported() async throws {
        let session = try await openKeys(.redis)
        #expect(try await session.listObjects(schema: nil).isEmpty)
        #expect(await failure { _ = try await session.browse(BrowseRequest(object: table("users"))) }?.isUnsupported == true)
    }
}
