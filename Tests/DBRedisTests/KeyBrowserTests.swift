import DBCore
import DBRedis
import Foundation
import Testing

@Suite("Redis: key browser", .timeLimit(.minutes(1)))
struct KeyBrowserTests {
    // MARK: Listing

    @Test func `Describes keys with type, expiration and size`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("s", .string(bytes("v")), ttl: 60_000)
        server.keyspace.put("h", .hash([(bytes("f"), bytes("v"))]))
        server.keyspace.put("z", .zset([(bytes("m"), "1")]))
        server.keyspace.put("j", .module("ReJSON-RL", "{}"))
        let page = try await server.connect().scanKeys(pattern: nil, cursor: nil, limit: 100)
        #expect(page.nextCursor == nil)
        let keys = Dictionary(uniqueKeysWithValues: page.keys.map { ($0.name, $0) })
        #expect(keys.mapValues(\.type) == ["s": .string, "h": .hash, "z": .sortedSet, "j": .other])
        #expect(keys["h"]?.ttl == nil)
        #expect(keys["s"].flatMap(\.ttl).map { $0 > .seconds(50) && $0 <= .seconds(60) } == true)
        #expect(keys["s"]?.sizeBytes == 56)
    }

    @Test func `Pages cover every key once, never with KEYS`() async throws {
        let server = try await FakeRedis(.init(repeatsInScans: true))
        for number in 0..<1000 { server.keyspace.put("k\(number)", .string(Data())) }
        let session = try await server.connect()
        var cursor: String?
        var found: Set<String> = []
        var pages = 0
        repeat {
            let page = try await session.scanKeys(pattern: nil, cursor: cursor, limit: 100)
            #expect(Set(page.keys.map(\.id)).count == page.keys.count)
            found.formUnion(page.keys.map(\.name))
            cursor = page.nextCursor
            pages += 1
        } while cursor != nil && pages < 100
        #expect(found.count == 1000)
        #expect((9...11).contains(pages))
        #expect(!server.names.contains("KEYS"))
    }

    @Test func `A key that the server repeats inside a page is listed once`() async throws {
        let server = try await FakeRedis(.init(repeatsInScans: true))
        for number in 100..<200 { server.keyspace.put("k\(number)", .string(Data())) }
        // The matches are the last keys of each scan, which the server repeats in the next one.
        let page = try await server.connect().scanKeys(pattern: "k*9", cursor: nil, limit: 10)
        #expect(page.keys.map(\.name) == (10..<20).map { "k\($0)9" })
    }

    @Test func `A pattern with few matches takes a bounded number of round trips`() async throws {
        let server = try await FakeRedis()
        for number in 0..<3000 { server.keyspace.put("user:\(number)", .string(Data())) }
        server.keyspace.put("zz:last", .string(Data()))
        let session = try await server.connect()
        let page = try await session.scanKeys(pattern: "zz:*", cursor: nil, limit: 10)
        #expect(page.keys.map(\.name) == ["zz:last"])
        #expect(page.nextCursor == nil)
        #expect(server.names.count { $0 == "SCAN" } <= 32)

        // A server that always has more to look at.
        server.on("SCAN", reply: "*2\r\n$2\r\n99\r\n*0\r\n")
        server.clearLog()
        let endless = try await session.scanKeys(pattern: "nothing*", cursor: nil, limit: 10)
        #expect(endless == KeyPage(keys: [], nextCursor: "99"))
        #expect(server.names.count { $0 == "SCAN" } == 32)
    }

    @Test func `Works without MEMORY USAGE or TYPE`() async throws {
        for setup in [FakeRedis.Setup(version: "3.2.0"), .init(forbidden: ["MEMORY", "TYPE", "PTTL"])] {
            let server = try await FakeRedis(setup)
            server.keyspace.put("k", .string(bytes("v")))
            let page = try await server.connect().scanKeys(pattern: "", cursor: nil, limit: 10)
            #expect(page.keys.map(\.name) == ["k"])
            #expect(page.keys.first?.sizeBytes == nil)
        }
    }

    @Test func `Keys keep their bytes and get a readable name`() async throws {
        let server = try await FakeRedis()
        let raw = Data([0x61, 0xFF, 0xC3, 0xB1, 0xE2, 0x82, 0x00])
        server.keyspace.databases[0] = [raw: .init(value: .string(bytes("binary key")))]
        let session = try await server.connect()
        let key = try #require(try await session.scanKeys(pattern: nil, cursor: nil, limit: 10).keys.first)
        #expect(key.rawKey == raw)
        #expect(key.name == "a\\xffñ\\xe2\\x82\0")
        #expect(try await session.readKey(key.rawKey, limit: 10)?.content.texts == [["binary key"]])
    }

    @Test func `Keys that vanish while listing are left out`() async throws {
        let server = try await FakeRedis()
        server.on("SCAN", reply: "*2\r\n$1\r\n0\r\n*2\r\n$4\r\ngone\r\n$4\r\nhere\r\n")
        server.keyspace.put("here", .string(Data()))
        #expect(try await server.connect().scanKeys(pattern: nil, cursor: nil, limit: 10).keys.map(\.name) == ["here"])
    }

    @Test func `A malformed scan is an error`() async throws {
        let server = try await FakeRedis()
        server.on("SCAN", reply: "*1\r\n$1\r\n0\r\n")
        let session = try await server.connect()
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) }?.isUnsupported == true)
        server.on("SCAN", nil)
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: "x", limit: 10) }?.serverError?.message == "invalid cursor")
    }

    // MARK: Reading

    @Test(arguments: ["7.4.0", "5.0.14"])
    func `Reads each type with its own columns`(version: String) async throws {
        let server = try await FakeRedis(.init(version: version))
        server.keyspace.put("string", .string(bytes("hello")))
        server.keyspace.put("hash", .hash([(bytes("f1"), bytes("v1")), (bytes("f2"), bytes("v2"))]))
        server.keyspace.put("list", .list([bytes("a"), bytes("b")]))
        server.keyspace.put("set", .set([bytes("m1"), bytes("m2")]))
        server.keyspace.put("zset", .zset([(bytes("one"), "1"), (bytes("pi"), "3.1415926535897931")]))
        server.keyspace.put("stream", .stream([("1-0", [bytes("a"), bytes("1")]), ("2-0", [bytes("a"), bytes("1"), bytes("a"), bytes("2")])]))
        let session = try await server.connect()
        func content(_ key: String) async throws -> ResultSet {
            let detail = try #require(try await session.readKey(bytes(key), limit: 100))
            #expect(detail.totalCount == nil)
            #expect(!detail.content.isTruncated)
            #expect(detail.attributes["encoding"] == "listpack")
            return detail.content
        }
        #expect(try await content("string").names == ["value"])
        #expect(try await content("string").rows == [[.text("hello")]])
        #expect(try await content("hash").names == ["field", "value"])
        #expect(try await content("hash").texts == [["f1", "v1"], ["f2", "v2"]])
        #expect(try await content("list").names == ["index", "value"])
        #expect(try await content("list").rows == [[.int(0), .text("a")], [.int(1), .text("b")]])
        #expect(try await content("set").names == ["member"])
        #expect(try await content("set").texts == [["m1"], ["m2"]])
        #expect(try await content("zset").names == ["member", "score"])
        #expect(try await content("zset").rows == [[.text("one"), .decimal("1")], [.text("pi"), .decimal("3.1415926535897931")]])
        #expect(try await content("stream").names == ["id", "fields"])
        #expect(try await content("stream").rows == [[.text("1-0"), .json(#"{"a":"1"}"#)], [.text("2-0"), .json(#"[["a","1"],["a","2"]]"#)]])
        #expect(try await session.readKey(bytes("missing"), limit: 100) == nil)
    }

    @Test func `The limit cuts the content and tells the total`() async throws {
        let server = try await FakeRedis(.init(repeatsInScans: true))
        let items = (0..<2500).map { bytes("item \($0)") }
        server.keyspace.put("list", .list(items))
        server.keyspace.put("set", .set(items))
        server.keyspace.put("hash", .hash(items.map { ($0, $0) }))
        server.keyspace.put("zset", .zset(items.map { ($0, "1") }))
        server.keyspace.put("stream", .stream((1...2500).map { ("\($0)-0", items.suffix(2)) }))
        let session = try await server.connect()
        for key in ["list", "set", "hash", "zset", "stream"] {
            let part = try #require(try await session.readKey(bytes(key), limit: 20))
            #expect(part.content.rows.count == 20, "\(key)")
            #expect(part.content.isTruncated)
            #expect(part.totalCount == 2500)
            let whole = try #require(try await session.readKey(bytes(key), limit: 5000))
            #expect(whole.content.rows.count == 2500, "\(key)")
            #expect(whole.totalCount == nil)
        }
    }

    /// The first page asks for so many elements that they do not fit in one reply. The limits are those of the key viewer and of
    /// the check before saving a field.
    @Test(arguments: [1000, 10_000])
    func `Hashes and sets with large elements open as far as they fit`(limit: Int) async throws {
        let server = try await FakeRedis()
        let value = Data(repeating: 0x61, count: 200_000)
        server.keyspace.put("hash", .hash((0..<700).map { (bytes("field \($0)"), value) }))
        server.keyspace.put("set", .set((0..<700).map { bytes("member \($0) ") + value }))
        let session = try await server.connect()
        for (key, command) in [("hash", "HSCAN"), ("set", "SSCAN")] {
            let detail = try #require(try await session.readKey(bytes(key), limit: limit))
            // 128 MB hold 670 elements of this size, as in a list.
            #expect(detail.content.rows.count == 670, "\(key)")
            #expect(detail.content.isTruncated)
            #expect(detail.totalCount == 700)
            #expect(detail.content.notices == ["Showing the first 128 MB."])
            #expect(server.log.filter { $0[0] == command }.map(\.last) == ["1000", "250", "250", "250"])
        }
        #expect(server.connectionCount == 1)
    }

    @Test func `One element that does not fit does not hide the ones before it`() async throws {
        let server = try await FakeRedis()
        let small = (0..<20).map { (field: bytes("f\($0)"), value: bytes("v")) }
        server.keyspace.put("h", .hash(small + [(bytes("huge"), Data(count: 130 << 20))]))
        let session = try await server.connect()
        let detail = try #require(try await session.readKey(bytes("h"), limit: 25))
        #expect(detail.content.texts == (0..<20).map { ["f\($0)", "v"] })
        #expect(detail.content.isTruncated)
        #expect(detail.totalCount == 21)
        server.keyspace.put("h", .hash([(bytes("huge"), Data(count: 130 << 20))]))
        let error = await failure { try await session.readKey(bytes("h"), limit: 10) }
        #expect(error == .unsupported("This is too large to show: even the smallest page is over 128 MB."))
        #expect(try await session.run("PING").texts == [["PONG"]])
    }

    @Test func `Long strings show only the start`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("big", .string(Data(repeating: 0x61, count: 20 << 20)))
        let detail = try #require(try await server.connect().readKey(bytes("big"), limit: 10))
        #expect(detail.content.isTruncated)
        #expect(detail.content.notices == ["Showing the first 8 MB of 20 MB."])
        #expect(detail.content.rows.first?.first?.displayText?.utf8.count == 8 << 20)
    }

    @Test func `Shows JSON and explains other module types`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("json", .module("ReJSON-RL", #"{"a":[1,2.50]}"#))
        server.keyspace.put("bloom", .module("MBbloom--", ""))
        let session = try await server.connect()
        let json = try #require(try await session.readKey(bytes("json"), limit: 10))
        #expect(json.content.rows == [[.json(#"{"a":[1,2.50]}"#)]])
        #expect(json.info.type == .other)
        let bloom = try #require(try await session.readKey(bytes("bloom"), limit: 10))
        #expect(bloom.attributes["type"] == "MBbloom--")
        #expect(bloom.content.rows.isEmpty)
        #expect(bloom.content.notices.count == 1)
    }
}
