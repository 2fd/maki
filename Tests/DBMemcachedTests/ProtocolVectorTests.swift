import DBCore
import DBMemcached
import Foundation
import Testing

/// Bytes copied from the documentation and from the test suite of memcached (tag 1.6.21), never produced by this client.
@Suite(.timeLimit(.minutes(1))) struct ProtocolVectorTests {
    struct Vector: Sendable, CustomTestStringConvertible {
        /// Where the bytes come from.
        var source: String
        var command: String
        var request: String
        var reply: String
        var columns: [String] = []
        var rows: [ResultRow] = []
        var affected: Int?
        var tag: String?
        var testDescription: String { "\(command.debugDescription) (\(source))" }
    }

    private func check(_ vector: Vector, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let server = try await ScriptedServer(reply: vector.reply)
        let session = try await MemcachedSession.open(server.endpoint)
        let result = try await session.run(vector.command)
        #expect(server.received == vector.request, sourceLocation: sourceLocation)
        #expect(result.columns.map(\.name) == vector.columns, sourceLocation: sourceLocation)
        #expect(result.rows == vector.rows, sourceLocation: sourceLocation)
        #expect(result.affectedRows == vector.affected, sourceLocation: sourceLocation)
        #expect(result.commandTag == vector.tag, sourceLocation: sourceLocation)
        #expect(!result.isTruncated, sourceLocation: sourceLocation)
        // The reply was consumed to its end.
        #expect(await session.isAlive, sourceLocation: sourceLocation)
        await session.close()
    }

    @Test(arguments: [
        Vector(source: "t/cas.t", command: "set foo 0 0 \"barval\"", request: "set foo 0 0 6\r\nbarval\r\n", reply: "STORED\r\n", affected: 1, tag: "STORED"),
        Vector(source: "t/cas.t", command: "cas foo 0 0 123 \"barva2\"", request: "cas foo 0 0 6 123\r\nbarva2\r\n", reply: "EXISTS\r\n",
               affected: 0, tag: "EXISTS"),
        Vector(source: "t/cas.t", command: "cas foo 0 0 6 123 \"barva2\"", request: "cas foo 0 0 6 123\r\nbarva2\r\n", reply: "NOT_FOUND\r\n",
               affected: 0, tag: "NOT_FOUND"),
        Vector(source: "protocol.txt, Storage commands", command: "add foo 5 90 \"x\"", request: "add foo 5 90 1\r\nx\r\n", reply: "NOT_STORED\r\n",
               affected: 0, tag: "NOT_STORED"),
        Vector(source: "protocol.txt: <bytes> may be zero", command: "set foo 0 0 \"\"", request: "set foo 0 0 0\r\n\r\n", reply: "STORED\r\n",
               affected: 1, tag: "STORED"),
        Vector(source: "t/stats.t", command: "delete foo", request: "delete foo\r\n", reply: "DELETED\r\n", affected: 1, tag: "DELETED"),
        Vector(source: "t/stats.t", command: "delete foo", request: "delete foo\r\n", reply: "NOT_FOUND\r\n", affected: 0, tag: "NOT_FOUND"),
        Vector(source: "t/touch.t", command: "touch foo 10", request: "touch foo 10\r\n", reply: "TOUCHED\r\n", affected: 1, tag: "TOUCHED"),
        Vector(source: "t/stats.t", command: "flush_all", request: "flush_all\r\n", reply: "OK\r\n", tag: "OK"),
        Vector(source: "protocol.txt, Other commands", command: "verbosity 1", request: "verbosity 1\r\n", reply: "OK\r\n", tag: "OK"),
        Vector(source: "t/incrdecr.t", command: "incr bug21 1", request: "incr bug21 1\r\n", reply: "9223372036854775808\r\n",
               columns: ["value"], rows: [[.uint(9_223_372_036_854_775_808)]], affected: 1),
        Vector(source: "t/incrdecr.t", command: "decr num 5", request: "decr num 5\r\n", reply: "0\r\n", columns: ["value"], rows: [[.int(0)]], affected: 1),
        Vector(source: "protocol.txt: the number MAY be space-padded at the end", command: "decr num 1", request: "decr num 1\r\n", reply: "9 \r\n",
               columns: ["value"], rows: [[.int(9)]], affected: 1),
        Vector(source: "t/incrdecr.t", command: "decr bogus 5", request: "decr bogus 5\r\n", reply: "NOT_FOUND\r\n", affected: 0, tag: "NOT_FOUND"),
        Vector(source: "protocol.txt, Other commands", command: "version", request: "version\r\n", reply: "VERSION 1.6.21\r\n",
               columns: ["version"], rows: [[.text("1.6.21")]]),
    ]) func storesAndChanges(vector: Vector) async throws { try await check(vector) }

    @Test(arguments: [
        Vector(source: "t/cas.t", command: "gets foo", request: "gets foo\r\n", reply: "END\r\n", columns: ["key", "value", "flags", "cas"]),
        Vector(source: "t/cas.t", command: "gets foo1 foo2", request: "gets foo1 foo2\r\n",
               reply: "VALUE foo1 0 1 2\r\n1\r\nVALUE foo2 0 1 3\r\n2\r\nEND\r\n", columns: ["key", "value", "flags", "cas"],
               rows: [[.text("foo1"), .text("1"), .int(0), .int(2)], [.text("foo2"), .text("2"), .int(0), .int(3)]]),
        Vector(source: "docs.memcached.org/protocols/meta, Pipelining", command: "get bar foooooooooooooooooooooooooooooooo baz",
               request: "get bar foooooooooooooooooooooooooooooooo baz\r\n", reply: "VALUE foooooooooooooooooooooooooooooooo 0 2\r\nhi\r\nEND\r\n",
               columns: ["key", "value", "flags"], rows: [[.text("foooooooooooooooooooooooooooooooo"), .text("hi"), .int(0)]]),
        // "it must use the length of the data block […] and not the fact that \r\n follows the end of the data block"
        Vector(source: "protocol.txt, introduction", command: "get k", request: "get k\r\n",
               reply: "VALUE k 4294967295 13\r\na\r\nEND\r\n\r\nb\r\n\r\nEND\r\n", columns: ["key", "value", "flags"],
               rows: [[.text("k"), .text("a\r\nEND\r\n\r\nb\r\n"), .int(4_294_967_295)]]),
        Vector(source: "protocol.txt, Get And Touch", command: "gats 60 foo", request: "gats 60 foo\r\n",
               reply: "VALUE foo 0 6 18446744073709551615\r\nfooval\r\nEND\r\n", columns: ["key", "value", "flags", "cas"],
               rows: [[.text("foo"), .text("fooval"), .int(0), .uint(.max)]]),
    ]) func retrieves(vector: Vector) async throws { try await check(vector) }

    @Test(arguments: [
        Vector(source: "protocol.txt, General-purpose statistics", command: "stats", request: "stats\r\n",
               reply: "STAT pid 23356\r\nSTAT version 1.6.21\r\nSTAT rusage_user 0.041000\r\nSTAT libevent 2.1.12-stable\r\nSTAT domain_socket \r\nEND\r\n",
               columns: ["name", "value"], rows: [
                   [.text("pid"), .int(23356)], [.text("version"), .text("1.6.21")], [.text("rusage_user"), .text("0.041000")],
                   [.text("libevent"), .text("2.1.12-stable")], [.text("domain_socket"), .text("")],
               ]),
        Vector(source: "protocol.txt, Item statistics", command: "stats items", request: "stats items\r\n", reply: "STAT items:1:number 60\r\nEND\r\n",
               columns: ["name", "value"], rows: [[.text("items:1:number"), .int(60)]]),
        Vector(source: "t/stats-detail.t", command: "stats detail dump", request: "stats detail dump\r\n",
               reply: "PREFIX foo get 0 hit 0 set 1 del 0\r\nEND\r\n", columns: ["name", "value"], rows: [[.text("foo"), .text("get 0 hit 0 set 1 del 0")]]),
        Vector(source: "t/stats-detail.t", command: "stats detail on", request: "stats detail on\r\n", reply: "OK\r\n", tag: "OK"),
        Vector(source: "t/stats.t", command: "stats reset", request: "stats reset\r\n", reply: "RESET\r\n", tag: "RESET"),
        Vector(source: "items.c, item_cachedump: \"ITEM %s [%d b; %llu s]\\r\\n\"", command: "stats cachedump 1 10", request: "stats cachedump 1 10\r\n",
               reply: "ITEM foo [6 b; 0 s]\r\nEND\r\n", columns: ["name", "value"], rows: [[.text("foo"), .text("[6 b; 0 s]")]]),
        // Lines end in LF and a space, unlike the rest of the protocol; "ie: %20 for a space".
        Vector(source: "crawler.c, crawler_metadump_eval, and protocol.txt, LRU_Crawler", command: "lru_crawler metadump all",
               request: "lru_crawler metadump all\r\n",
               reply: "key=n%2Cfoo exp=-1 la=1720000000 cas=5 fetch=no cls=1 size=63 \nkey=a%20b exp=1720000090 la=1720000001 cas=6 fetch=yes cls=1 size=64 flags=7 \nEND\r\n",
               columns: ["key", "exp", "la", "cas", "fetch", "cls", "size", "flags"], rows: [
                   [.text("n,foo"), .int(-1), .int(1_720_000_000), .int(5), .text("no"), .int(1), .int(63), .null],
                   [.text("a b"), .int(1_720_000_090), .int(1_720_000_001), .int(6), .text("yes"), .int(1), .int(64), .int(7)],
               ]),
        Vector(source: "protocol.txt: \"OK\" to indicate successful launch", command: "lru_crawler metadump 1", request: "lru_crawler metadump 1\r\n",
               reply: "OK\r\nkey=a exp=-1\nEND\r\n", columns: ["key", "exp"], rows: [[.text("a"), .int(-1)]]),
        Vector(source: "proto_text.c, CRAWLER_NOTSTARTED", command: "lru_crawler metadump hash", request: "lru_crawler metadump hash\r\n",
               reply: "NOTSTARTED no items to crawl\r\n"),
    ]) func readsStatisticsAndKeyLists(vector: Vector) async throws { try await check(vector) }

    private static let metaDocs = "docs.memcached.org/protocols/meta"

    @Test(arguments: [
        Vector(source: metaDocs, command: "ms foo 2 T90 F1 \"hi\"", request: "ms foo 2 T90 F1\r\nhi\r\n", reply: "HD\r\n", affected: 1, tag: "HD"),
        Vector(source: metaDocs, command: "mg foo t f v", request: "mg foo t f v\r\n", reply: "VA 2 t78 f1\r\nhi\r\n",
               columns: ["ttl", "flags", "value"], rows: [[.int(78), .int(1), .text("hi")]], tag: "VA"),
        Vector(source: metaDocs, command: "mg 44OG44K544OI b v k", request: "mg 44OG44K544OI b v k\r\n", reply: "VA 2 k44OG44K544OI b\r\nhi\r\n",
               columns: ["key", "base64", "value"], rows: [[.text("44OG44K544OI"), .bool(true), .text("hi")]], tag: "VA"),
        Vector(source: metaDocs, command: "mg foo f c v N30", request: "mg foo f c v N30\r\n", reply: "VA 0 f0 c2 W\r\n\r\n",
               columns: ["flags", "cas", "won", "value"], rows: [[.int(0), .int(2), .bool(true), .text("")]], tag: "VA"),
        Vector(source: metaDocs, command: "mg foo t c v", request: "mg foo t c v\r\n", reply: "VA 4 t29 c777 W X\r\ndata\r\n",
               columns: ["ttl", "cas", "won", "stale", "value"], rows: [[.int(29), .int(777), .bool(true), .bool(true), .text("data")]], tag: "VA"),
        Vector(source: metaDocs, command: "mg foo t c v Oopaque", request: "mg foo t c v Oopaque\r\n", reply: "VA 2 t-1 c2 Oopaque\r\nhi\r\n",
               columns: ["ttl", "cas", "opaque", "value"], rows: [[.int(-1), .int(2), .text("opaque"), .text("hi")]], tag: "VA"),
        Vector(source: metaDocs, command: "mg foo c", request: "mg foo c\r\n", reply: "HD c500\r\n", columns: ["cas"], rows: [[.int(500)]], tag: "HD"),
        Vector(source: "protocol.txt, Meta Get", command: "mg foo v", request: "mg foo v\r\n", reply: "EN\r\n", tag: "EN"),
        Vector(source: metaDocs, command: "ms foo 2 C72 E73 \"hi\"", request: "ms foo 2 C72 E73\r\nhi\r\n", reply: "EX\r\n", affected: 0, tag: "EX"),
        Vector(source: "t/metaget.t", command: "ms a 1 s \"1\"", request: "ms a 1 s\r\n1\r\n", reply: "HD s1\r\n", columns: ["size"], rows: [[.int(1)]],
               affected: 1, tag: "HD"),
        Vector(source: metaDocs, command: "md foo", request: "md foo\r\n", reply: "HD\r\n", affected: 1, tag: "HD"),
        Vector(source: "protocol.txt, Meta Delete", command: "md foo", request: "md foo\r\n", reply: "NF\r\n", affected: 0, tag: "NF"),
        Vector(source: "protocol.txt, Meta Arithmetic", command: "ma mo v", request: "ma mo v\r\n", reply: "VA 1\r\n2\r\n",
               columns: ["value"], rows: [[.text("2")]], affected: 1, tag: "VA"),
        Vector(source: metaDocs, command: "mn", request: "mn\r\n", reply: "MN\r\n", tag: "MN"),
        Vector(source: "protocol.txt, Meta Debug", command: "me foo", request: "me foo\r\n", reply: "ME foo exp=-1 la=3 cas=2 fetch=no cls=1 size=63\r\n",
               columns: ["key", "exp", "la", "cas", "fetch", "cls", "size"],
               rows: [[.text("foo"), .int(-1), .int(3), .int(2), .text("no"), .int(1), .int(63)]], tag: "ME"),
    ]) func runsMetaCommands(vector: Vector) async throws { try await check(vector) }

    /// The connection stays in step after an error line, so the session goes on with it.
    @Test(arguments: [
        ("incr text 1", "CLIENT_ERROR cannot increment or decrement non-numeric value\r\n", // t/incrdecr.t
         ServerError(message: "cannot increment or decrement non-numeric value", code: "CLIENT_ERROR")),
        ("flush_all", "SERVER_ERROR out of memory\r\n", ServerError(message: "out of memory", code: "SERVER_ERROR")),
        ("stats foo", "ERROR\r\n", ServerError(message: "The server rejected the command.", code: "ERROR",
                                               hint: "This server may be too old for it, or have it disabled.")),
        ("lru_crawler metadump 200", "BADCLASS invalid class id\r\n", ServerError(message: "invalid class id", code: "BADCLASS")), // proto_text.c
        ("lru_crawler metadump all", "key=a exp=-1\nERROR locked try again later\r\n", ServerError(message: "locked try again later", code: "ERROR")), // crawler.c
        ("get a", "SERVER_ERROR \u{1B}[31mred\u{202E}\tx\r\n", ServerError(message: "[31mred x", code: "SERVER_ERROR")),
    ]) func reportsServerErrors(command: String, reply: String, expected: ServerError) async throws {
        let server = try await ScriptedServer(reply: reply)
        let session = try await MemcachedSession.open(server.endpoint)
        for _ in 0..<2 { #expect(await failure { try await session.run(command) } == .server(expected)) }
        #expect(await session.isAlive)
        #expect(server.connectionCount == 1)
    }

    /// t/stats.t: the value is too large. The reply does not say whether the block was read, so the next command uses another connection.
    @Test func startsAgainAfterAStorageError() async throws {
        let server = try await ScriptedServer(reply: "SERVER_ERROR object too large for cache\r\n")
        let session = try await MemcachedSession.open(server.endpoint, purpose: .agent(readOnly: false))
        for count in 1...2 {
            #expect(await failure { try await session.run("set k 0 0 \"v\"") }
                == .server(ServerError(message: "object too large for cache", code: "SERVER_ERROR")))
            #expect(server.connectionCount == count)
            #expect(await session.isAlive)
        }
    }

    @Test func saysHowManyKeysWereNotFound() async throws {
        let server = try await ScriptedServer(reply: "VALUE a 0 1\r\n1\r\nEND\r\n")
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(try await session.run("get a b c").notices == ["2 keys were not found."])
        #expect(try await session.run("get a b").notices == ["1 key was not found."])
        #expect(try await session.run("get a").notices == [])
    }

    @Test func keepsBytesThatAreNotText() async throws {
        let value = Data([0x00, 0xFF, 0x0D, 0x0A, 0x80])
        let server = try await ScriptedServer(reply: Data("VALUE k 0 5\r\n".utf8) + value + Data("\r\nEND\r\n".utf8))
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(try await session.run("get k").rows == [[.text("k"), .bytes(value), .int(0)]])
    }
}
