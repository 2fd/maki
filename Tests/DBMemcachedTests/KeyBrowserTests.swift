import DBCore
import DBMemcached
import Foundation
import Synchronization
import Testing

private func key(_ text: String) -> Data { Data(text.utf8) }

@Suite(.timeLimit(.minutes(1))) struct KeyListTests {
    private final class Counter: Sendable { let value = Mutex(0) }

    private func names(_ session: MemcachedSession, _ pattern: String?, limit: Int = 1_000) async throws -> [String] {
        let page = try await session.scanKeys(pattern: pattern, cursor: nil, limit: limit)
        #expect(page.nextCursor == nil)
        return page.keys.map(\.name)
    }

    @Test func listsKeysWithTheirExpirationAndSize() async throws {
        let fake = try await FakeMemcached()
        fake.set("user:1", "Ana")
        fake.set("user:2", "Luis", ttl: 500)
        fake.set(Data([0x61, 0xFF, 0x62]), Data())
        fake.set("ñandú", "x")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let page = try await session.scanKeys(pattern: nil, cursor: nil, limit: 10)
        #expect(page.nextCursor == nil)
        #expect(page.keys.map(\.name) == ["user:1", "user:2", "a\\xffb", "ñandú"])
        #expect(page.keys.map(\.rawKey) == [key("user:1"), key("user:2"), Data([0x61, 0xFF, 0x62]), key("ñandú")])
        #expect(page.keys.allSatisfy { $0.type == .string })
        #expect(page.keys[0].ttl == nil && page.keys[0].sizeBytes == 59)
        let ttl = try #require(page.keys[1].ttl)
        #expect(ttl > .seconds(490) && ttl <= .seconds(500))
        // Any key of the list can be opened.
        for info in page.keys { #expect(try await session.readKey(info.rawKey, limit: 1)?.info.name == info.name) }
    }

    /// Keys stored in base64 through `ms <key> b` can have any byte, and the list shows them decoded.
    @Test func showsKeysWithAnyByte() async throws {
        let server = try await LoopbackServer { peer, _ in
            while case let data = try await peer.receive(), !data.isEmpty {
                switch String(decoding: data, as: UTF8.self) {
                case "version\r\n": try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
                case "stats\r\n": try await peer.send(Data("END\r\n".utf8))
                default: try await peer.send(Data("""
                    key=%E2%82 exp=9223372036854775807 size=1
                    key=%F0%9F%98%80%F0%9F%98 exp=-9 size=-1
                    key=a%00%0D%0A%20b exp=1 size=99999999999999999999
                    key=50%25%zz%4 exp=x
                    key= exp=
                    END

                    """.utf8))
                }
            }
        }
        let session = try await MemcachedSession.open(server.endpoint)
        let keys = try await session.scanKeys(pattern: nil, cursor: nil, limit: 10).keys
        #expect(keys.map(\.name) == ["\\xe2\\x82", "😀\\xf0\\x9f\\x98", "a\\x00\\x0d\\x0a b", "50%%zz%4", ""])
        #expect(keys[2].rawKey == Data("a\0\r\n b".utf8) && keys[2].ttl == .zero)
        #expect(keys.map(\.sizeBytes) == [1, nil, nil, nil, nil])
        // Text commands cannot carry such a key.
        #expect(await failure { try await session.readKey(keys[2].rawKey, limit: 1) }?.kind == "unsupported")
    }

    /// Expirations in the list are Unix times of the server, whose clock may be wrong.
    @Test(arguments: [Int64(86_400), -86_400]) func usesTheClockOfTheServer(skew: Int64) async throws {
        let fake = try await FakeMemcached(.init(clockSkew: skew))
        fake.set("a", "1", ttl: 500)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let ttl = try #require(try await session.scanKeys(pattern: "*", cursor: nil, limit: 10).keys.first?.ttl)
        #expect(ttl > .seconds(490) && ttl <= .seconds(501))
    }

    @Test(arguments: [
        (nil, 9), ("", 9), ("*", 9), ("user:*", 3), ("*:1", 2), ("user:?", 2), ("user:??", 1), ("u*r:*1*", 2), ("[us]*:1", 2), ("[^u]*", 6), ("user:[1-2]", 2),
        ("user:[2-1]", 2), ("[x", 0), ("[*", 1), ("a\\*b*", 1), ("a[*]b?", 0), ("a[\\]*]b*", 1), ("**user**", 3), ("*zzz", 0), ("USER:*", 0),
        ("a*a*a*a*a*a*a*a*a*a*a*b", 0), ("x-[a-]", 1), ("?andú*", 0), ("??andú*", 1), ("*\\", 1),
    ] as [(String?, Int)]) func filtersWithGlobSyntax(pattern: String?, count: Int) async throws {
        let fake = try await FakeMemcached()
        for name in ["user:1", "user:2", "user:10", "session:1", "a*b", "[tag", "x--", "ñandú", "back\\"] { fake.set(name, "1") }
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(try await names(session, pattern).count == count)
    }

    @Test func aHugePatternIsNotAProblem() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<2_000 { fake.set(String(repeating: "a", count: 200) + String(number), "1") }
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let start = ContinuousClock.now
        #expect(try await names(session, String(repeating: "*a", count: 200_000)) == [])
        #expect(try await names(session, String(repeating: "*a", count: 120) + "*b") == [])
        #expect(start.duration(to: .now) < .seconds(10))
    }

    /// One dump serves all the pages: a second one would find the keys in another order.
    @Test func servesPagesFromOneDump() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<25 { fake.set("k\(number)", "1") }
        let session = try await MemcachedSession.open(fake.server.endpoint)
        var names: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await session.scanKeys(pattern: "k*", cursor: cursor, limit: 10)
            names += page.keys.map(\.name)
            cursor = page.nextCursor
            pages += 1
        } while cursor != nil && pages < 10
        #expect(pages == 3)
        #expect(names == (0..<25).map { "k\($0)" })
        #expect(fake.commands.filter { $0.hasPrefix("lru_crawler") }.count == 1)
        // The first page is always fresh.
        fake.set("k25", "1")
        #expect(try await session.scanKeys(pattern: "k*", cursor: nil, limit: 100).keys.count == 26)
    }

    @Test func aCursorWorksInAnotherSession() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<25 { fake.set("k\(number)", "1") }
        let cursor = try await MemcachedSession.open(fake.server.endpoint).scanKeys(pattern: "k*", cursor: nil, limit: 10).nextCursor
        let page = try await MemcachedSession.open(fake.server.endpoint).scanKeys(pattern: "k*", cursor: cursor, limit: 100)
        #expect(page.keys.map(\.name) == (10..<25).map { "k\($0)" })
        #expect(page.nextCursor == nil)
    }

    @Test(arguments: ["", "x", "1", "1:", "-1:0", "1:2:3", "99999999999999999999:0"]) func rejectsForeignCursors(cursor: String) async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: cursor, limit: 10) }?.kind == "syntax")
        // Beyond the end there is nothing.
        fake.set("a", "1")
        #expect(try await session.scanKeys(pattern: nil, cursor: "9223372036854775807:9223372036854775807", limit: .max).keys == [])
    }

    /// The first page keeps at most 50,000 keys; the rest is still reachable.
    @Test func reachesEveryKeyOfALargeCache() async throws {
        var reply = Data()
        for number in 0..<120_000 { reply += Data("key=k\(number) exp=-1 la=1 cas=1 fetch=no cls=1 size=50\n".utf8) }
        reply += Data("END\r\n".utf8)
        let dump = reply, dumps = Counter()
        let server = try await LoopbackServer { peer, _ in
            while case let data = try await peer.receive(), !data.isEmpty {
                switch String(decoding: data, as: UTF8.self) {
                case "version\r\n": try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
                case "stats\r\n": try await peer.send(Data("STAT time 1720000000\r\nEND\r\n".utf8))
                default:
                    dumps.value.withLock { $0 += 1 }
                    try await peer.send(dump)
                }
            }
        }
        let session = try await MemcachedSession.open(server.endpoint)
        var count = 0
        var last: String?
        var cursor: String?
        repeat {
            let page = try await session.scanKeys(pattern: nil, cursor: cursor, limit: 30_000)
            count += page.keys.count
            last = page.keys.last?.name
            cursor = page.nextCursor
        } while cursor != nil && count < 200_000
        #expect(count == 120_000 && last == "k119999")
        #expect(dumps.value.withLock { $0 } == 3)
        #expect(await session.isAlive)
    }

    /// proto_text.c: "ERROR metadump not allowed", "CLIENT_ERROR lru crawler disabled"; "ERROR" where the command does not exist.
    @Test(arguments: ["ERROR", "ERROR metadump not allowed", "CLIENT_ERROR lru crawler disabled"])
    func explainsWhenListingIsNotAllowed(refusal: String) async throws {
        let fake = try await FakeMemcached(.init(crawlerRefusal: refusal))
        fake.set("user:1", "Ana", ttl: 100)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let error = await failure { try await session.scanKeys(pattern: "user:*", cursor: nil, limit: 10) }
        #expect(error?.kind == "unsupported")
        #expect(error?.localizedDescription.contains("does not allow listing keys") == true)
        #expect(await session.isAlive)
        // An exact key still works.
        let page = try await session.scanKeys(pattern: "user:1", cursor: nil, limit: 10)
        #expect(page.keys.map(\.name) == ["user:1"] && page.nextCursor == nil)
        #expect(page.keys.first?.ttl != nil && page.keys.first?.sizeBytes == 3)
        #expect(try await session.scanKeys(pattern: "user:2", cursor: nil, limit: 10).keys == [])
        #expect(try await session.scanKeys(pattern: "not a key", cursor: nil, limit: 10).keys == [])
    }

    /// The key list of these versions has no end, so waiting for it would never finish.
    @Test(arguments: ["1.4.31", "1.4.39", "1.5.0", "1.5.3", "1.5.3_1ubuntu"])
    func refusesToListWhereTheListHasNoEnd(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("user:1", "Ana")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        for error in [await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) },
                      await failure { try await session.run("lru_crawler metadump all") }] {
            #expect(error?.kind == "unsupported")
            #expect(error?.localizedDescription.contains("this server reports version \(version)") == true)
        }
        #expect(!fake.commands.contains { $0.hasPrefix("lru_crawler") })
        // An exact key still works, on the same connection.
        #expect(try await session.scanKeys(pattern: "user:1", cursor: nil, limit: 10).keys.map(\.name) == ["user:1"])
        #expect(fake.server.connectionCount == 1)
    }

    @Test(arguments: ["1.5.4", "1.5.22", "1.6.0"]) func listsSinceTheListHasAnEnd(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("user:1", "Ana")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(try await names(session, nil) == ["user:1"])
        #expect(try await session.run("lru_crawler metadump all").rows.count == 1)
    }

    /// Without a version there is no way to know whether an end will come. What arrived until then is not shown as if it were all.
    @Test(arguments: [true, false]) func aSilentServerDoesNotHoldTheListForEver(sendsKeys: Bool) async throws {
        let fake = try await FakeMemcached(.init(version: "proxy", ignores: { !sendsKeys && $0.hasPrefix("lru_crawler") }))
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint, timeout: .seconds(1))
        for error in [await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) },
                      await failure { try await session.run("lru_crawler metadump all", timeout: nil) }] {
            #expect(error == .timeout("The server stopped answering before the end of the key list."))
        }
        // Each one closes its connection, where the rest of the list could still arrive.
        #expect(try await session.run("get a").rows.count == 1)
        #expect(fake.server.connectionCount == 3)
    }

    /// The limit is for the silence, not for the whole list.
    @Test func aSlowListArrivesWhole() async throws {
        let server = try await LoopbackServer { peer, _ in
            while case let data = try await peer.receive(), !data.isEmpty {
                switch String(decoding: data, as: UTF8.self) {
                case "version\r\n": try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
                case "stats\r\n": try await peer.send(Data("END\r\n".utf8))
                default:
                    for number in 0..<8 {
                        try await peer.send(Data("key=k\(number) exp=-1\n".utf8))
                        try await Task.sleep(for: .milliseconds(300))
                    }
                    try await peer.send(Data("END\r\n".utf8))
                }
            }
        }
        let session = try await MemcachedSession.open(server.endpoint, timeout: .seconds(2))
        #expect(try await names(session, nil).count == 8)
    }

    /// Reconnecting may lead to another server, e.g. behind a load balancer or after an update.
    @Test func asksForTheVersionOfTheServerThatWillAnswer() async throws {
        let server = try await LoopbackServer { peer, index in
            while case let data = try await peer.receive(), !data.isEmpty {
                switch String(decoding: data, as: UTF8.self) {
                case "version\r\n": try await peer.send(Data("VERSION \(index == 0 ? "1.6.21" : "1.5.3")\r\n".utf8))
                case "stats\r\n": try await peer.send(Data("END\r\n".utf8))
                default: try await peer.send(Data("key=a exp=-1\n".utf8))
                }
            }
        }
        let session = try await MemcachedSession.open(server.endpoint)
        server.dropConnections()
        try await eventually { await !session.isAlive }
        #expect(await failure { try await session.run("lru_crawler metadump all", timeout: nil) }?.kind == "unsupported")
        #expect(server.connectionCount == 2)
    }

    @Test func aFailureThatPassesIsNotUnsupported() async throws {
        let fake = try await FakeMemcached(.init(crawlerRefusal: "ERROR locked try again later"))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.scanKeys(pattern: nil, cursor: nil, limit: 10) }
            == .server(ServerError(message: "locked try again later", code: "ERROR")))
    }

    @Test func waitsForABusyCrawler() async throws {
        let fake = try await FakeMemcached(.init(busyReplies: 2))
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(try await names(session, nil) == ["a"])
        let busy = try await FakeMemcached(.init(busyReplies: 100))
        let other = try await MemcachedSession.open(busy.server.endpoint)
        #expect(await failure { try await other.scanKeys(pattern: nil, cursor: nil, limit: 10) }
            == .server(ServerError(message: "currently processing crawler request", code: "BUSY")))
    }

    @Test func anEmptyCacheHasNoKeys() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(try await names(session, nil) == [])
    }
}

@Suite(.timeLimit(.minutes(1))) struct KeyEditingTests {
    private static let versions = ["1.4.39", "1.6.0", "1.6.21"]

    @Test func readsAKey() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "ñ\r\nEND\r\n", flags: 42, ttl: 300)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let detail = try #require(try await session.readKey(key("a"), limit: 10))
        #expect(detail.content.columns.map(\.name) == ["value"] && detail.content.rows == [[.text("ñ\r\nEND\r\n")]])
        #expect(detail.attributes == ["flags": "42", "cas": "1"])
        #expect(detail.info.sizeBytes == 9 && detail.info.name == "a" && detail.info.type == .string)
        let ttl = try #require(detail.info.ttl)
        #expect(ttl > .seconds(290) && ttl <= .seconds(300))
        #expect(try await session.readKey(key("b"), limit: 10) == nil)
        fake.set(Data([0xC3, 0x28]), Data([0xFF, 0x00]))
        let binary = try #require(try await session.readKey(Data([0xC3, 0x28]), limit: 10))
        #expect(binary.content.rows == [[.bytes(Data([0xFF, 0x00]))]] && binary.content.columns[0].kind == .binary)
        #expect(binary.info.name == "\\xc3(" && binary.info.ttl == nil)
    }

    /// `mg` exists since 1.6: before that, the server cannot tell the expiration of a key.
    @Test func saysWhenTheExpirationIsUnknown() async throws {
        let old = try await FakeMemcached(.init(version: "1.5.22"))
        old.set("a", "1", ttl: 300)
        let detail = try #require(try await MemcachedSession.open(old.server.endpoint).readKey(key("a"), limit: 1))
        #expect(detail.info.ttl == nil && detail.attributes["ttl"] == "unknown")
        let new = try await FakeMemcached(.init(version: "1.6.0"))
        new.set("a", "1")
        let other = try #require(try await MemcachedSession.open(new.server.endpoint).readKey(key("a"), limit: 1))
        #expect(other.info.ttl == nil && other.attributes["ttl"] == nil)
    }

    @Test(arguments: ["", "a b", "a\r\nflush_all", "a\nflush_all\r\n", "a\u{0}", "a\tb", "a\u{7F}", String(repeating: "k", count: 251)])
    func refusesKeysThatCouldInjectCommands(name: String) async throws {
        let fake = try await FakeMemcached()
        fake.set("precious", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let bad = key(name)
        #expect(await failure { try await session.readKey(bad, limit: 1) }?.kind == "unsupported")
        for mutation in [KeyMutation.setString(key: bad, value: bad), .setTTL(key: bad, ttl: .seconds(5)), .delete(keys: [key("precious"), bad])] {
            #expect(await failure { try await session.mutate(mutation) }?.kind == "unsupported")
        }
        #expect(try await session.scanKeys(pattern: name.isEmpty ? "a b" : name, cursor: nil, limit: 10).keys == [])
        #expect(fake.commands == [])
        #expect(fake.item("precious") != nil)
    }

    @Test(arguments: versions) func valuesCannotInjectCommands(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("precious", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        for value in ["\r\nflush_all\r\n", "flush_all\r\n", "x\r\nEND\r\nset precious 0 0 1\r\n2", ""] {
            try await session.mutate(.setString(key: key("a"), value: key(value)))
            #expect(fake.item("a")?.value == key(value))
        }
        #expect(fake.item("precious")?.value == key("1"))
        #expect(!fake.commands.contains("flush_all"))
    }

    // MARK: Values

    @Test func keepsFlagsAndExpiration() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1", flags: 7, ttl: 500)
        fake.set("b", "1", flags: 9)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.setString(key: key("a"), value: key("2")))
        try await session.mutate(.setString(key: key("b"), value: key("2")))
        let first = try #require(fake.item("a")), second = try #require(fake.item("b"))
        #expect(first.value == key("2") && first.flags == 7)
        #expect(try #require(first.expiration) - fake.now > 490)
        #expect(second.value == key("2") && second.flags == 9 && second.expiration == nil)
    }

    /// An expiration above 30 days is sent as a Unix time, which only makes sense with the clock of the server.
    @Test(arguments: [Int64(0), 864_000, -864_000]) func keepsLongExpirations(skew: Int64) async throws {
        let fake = try await FakeMemcached(.init(clockSkew: skew))
        let days40: Int64 = 40 * 86_400
        fake.set("a", "1", ttl: days40)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.setString(key: key("a"), value: key("2")))
        #expect(abs(try #require(fake.item("a")?.expiration) - fake.now - days40) <= 5)
        try await session.mutate(.setTTL(key: key("a"), ttl: .seconds(days40 + 1_000)))
        #expect(abs(try #require(fake.item("a")?.expiration) - fake.now - days40 - 1_000) <= 5)
    }

    /// `mg` says 0 in the last second of a key, and an expiration of 0 would keep it forever.
    @Test func aKeyAboutToExpireDoesNotBecomePermanent() async throws {
        let server = try await LoopbackServer { peer, _ in
            while case let data = try await peer.receive(), !data.isEmpty {
                switch String(decoding: data, as: UTF8.self) {
                case "version\r\n": try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
                case "mg a c f t\r\n": try await peer.send(Data("HD c5 f3 t0\r\n".utf8))
                case "cas a 3 1 1 5\r\n2\r\n": try await peer.send(Data("STORED\r\n".utf8))
                default: try await peer.send(Data("ERROR\r\n".utf8))
                }
            }
        }
        let session = try await MemcachedSession.open(server.endpoint)
        try await session.mutate(.setString(key: key("a"), value: key("2")))
    }

    @Test(arguments: versions) func doesNotOverwriteAChangeMadeSinceTheKeyWasRead(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        _ = try await session.readKey(key("a"), limit: 1)
        fake.set("a", "from someone else")
        for _ in 0..<2 { #expect(await failure { try await session.mutate(.setString(key: key("a"), value: key("2"))) }?.kind == "conflict") }
        #expect(fake.item("a")?.value == key("from someone else"))
        // After reading it again, the user knows what is being replaced.
        _ = try await session.readKey(key("a"), limit: 1)
        try await session.mutate(.setString(key: key("a"), value: key("2")))
        #expect(fake.item("a")?.value == key("2"))
        try await session.mutate(.setString(key: key("a"), value: key("3")))
        #expect(fake.item("a")?.value == key("3"))
    }

    /// The change happens between the two commands that an edit needs.
    @Test(arguments: versions) func noticesAChangeDuringTheEdit(version: String) async throws {
        let isDone = Mutex(false)
        let fake = try await FakeMemcached(.init(version: version, beforeCommand: { fake, command in
            guard command.hasPrefix("cas a"), isDone.withLock({ let old = $0; $0 = true; return !old }) else { return }
            fake.set("a", "from someone else")
        }))
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        #expect(await failure { try await session.mutate(.setString(key: key("a"), value: key("2"))) }?.kind == "conflict")
        #expect(fake.item("a")?.value == key("from someone else"))
    }

    @Test(arguments: versions) func createsKeysAndNoticesLostOnes(version: String) async throws {
        let fake = try await FakeMemcached(.init(version: version))
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.setString(key: key("new"), value: key("1")))
        #expect(fake.item("new")?.value == key("1") && fake.item("new")?.expiration == nil)
        _ = try await session.readKey(key("new"), limit: 1)
        fake.remove("new")
        #expect(await failure { try await session.mutate(.setString(key: key("new"), value: key("2"))) }?.kind == "conflict")
        #expect(fake.item("new") == nil)
        #expect(try await session.readKey(key("new"), limit: 1) == nil)
        try await session.mutate(.setString(key: key("new"), value: key("3")))
        #expect(fake.item("new")?.value == key("3"))
    }

    @Test func worksWithoutCAS() async throws {
        let fake = try await FakeMemcached(.init(hasCAS: false))
        fake.set("a", "1", flags: 5, ttl: 100)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        _ = try await session.readKey(key("a"), limit: 1)
        try await session.mutate(.setString(key: key("a"), value: key("2")))
        #expect(fake.item("a")?.value == key("2") && fake.item("a")?.flags == 5 && fake.item("a")?.expiration != nil)
    }

    @Test func reportsAValueThatIsTooLarge() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let value = Data(repeating: 0x61, count: 2 << 20)
        #expect(await failure { try await session.mutate(.setString(key: key("a"), value: value)) }
            == .server(ServerError(message: "object too large for cache", code: "SERVER_ERROR")))
        #expect(fake.item("a")?.value == key("1"))
        #expect(await failure { try await session.mutate(.setString(key: key("a"), value: Data(count: 65 << 20))) }?.kind == "unsupported")
        #expect(try await session.readKey(key("a"), limit: 1) != nil)
    }

    @Test func readsAndWritesAMegabyte() async throws {
        let fake = try await FakeMemcached()
        let value = Data((0..<1 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.setString(key: key("a"), value: value))
        #expect(try await session.readKey(key("a"), limit: 1)?.content.rows == [[.bytes(value)]])
    }

    // MARK: Expiration, deletion and what Memcached lacks

    @Test func changesTheExpiration() async throws {
        let fake = try await FakeMemcached()
        fake.set("a", "1", flags: 7)
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.setTTL(key: key("a"), ttl: .milliseconds(99_500)))
        #expect(abs(try #require(fake.item("a")?.expiration) - fake.now - 100) <= 2)
        try await session.mutate(.setTTL(key: key("a"), ttl: nil))
        #expect(fake.item("a")?.expiration == nil && fake.item("a")?.flags == 7)
        #expect(await failure { try await session.mutate(.setTTL(key: key("b"), ttl: nil)) }?.kind == "conflict")
        for ttl in [Duration.zero, .seconds(-5), .seconds(Int64.max), .seconds(100 * 365 * 86_400)] {
            #expect(await failure { try await session.mutate(.setTTL(key: key("a"), ttl: ttl)) }?.kind == "unsupported")
        }
        #expect(fake.item("a")?.expiration == nil)
    }

    @Test func deletesManyKeys() async throws {
        let fake = try await FakeMemcached()
        for number in 0..<250 { fake.set("k\(number)", "1") }
        fake.set("other", "1")
        let session = try await MemcachedSession.open(fake.server.endpoint)
        try await session.mutate(.delete(keys: (0..<260).map { key("k\($0)") }))
        #expect(try await session.scanKeys(pattern: nil, cursor: nil, limit: 500).keys.map(\.name) == ["other"])
        try await session.mutate(.delete(keys: []))
    }

    @Test func aFailedDeleteDoesNotLoseTrackOfTheOthers() async throws {
        let server = try await LoopbackServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
            _ = try await peer.receive()
            try await peer.send(Data("DELETED\r\nSERVER_ERROR out of memory\r\nNOT_FOUND\r\n".utf8))
            _ = try await peer.receive()
            try await peer.send(Data("VERSION 1.6.21\r\n".utf8))
        }
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(await failure { try await session.mutate(.delete(keys: [key("a"), key("b"), key("c")])) }
            == .server(ServerError(message: "out of memory", code: "SERVER_ERROR")))
        #expect(await session.isAlive)
        try await session.ping()
    }

    @Test func refusesWhatMemcachedLacks() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        let a = key("a")
        for mutation in [KeyMutation.rename(key: a, to: a), .setHashField(key: a, field: a, value: a), .deleteHashField(key: a, field: a)] {
            #expect(await failure { try await session.mutate(mutation) }?.kind == "unsupported")
        }
        #expect(fake.commands == [])
    }
}
