import DBCore
import DBRedis
import Foundation
import Testing

@Suite("Redis: executing", .timeLimit(.minutes(1)))
struct ExecuteTests {
    // MARK: Layout of replies

    /// Replies of the command reference, in both protocol versions, must look the same.
    @Test(arguments: [
        ("HGETALL h", "*4\r\n$2\r\nf1\r\n$1\r\n1\r\n$2\r\nf2\r\n$1\r\n2\r\n", "%2\r\n$2\r\nf1\r\n$1\r\n1\r\n$2\r\nf2\r\n$1\r\n2\r\n",
         ["field", "value"], [["f1", "1"], ["f2", "2"]]),
        ("CONFIG GET save", "*2\r\n$4\r\nsave\r\n$0\r\n\r\n", "%1\r\n$4\r\nsave\r\n$0\r\n\r\n", ["field", "value"], [["save", ""]]),
        ("ZRANGE z 0 -1 WITHSCORES", "*4\r\n$3\r\none\r\n$1\r\n1\r\n$3\r\ntwo\r\n$3\r\n2.5\r\n",
         "*2\r\n*2\r\n$3\r\none\r\n,1\r\n*2\r\n$3\r\ntwo\r\n,2.5\r\n", ["member", "score"], [["one", "1"], ["two", "2.5"]]),
        ("ZPOPMIN z", "*2\r\n$3\r\none\r\n$1\r\n1\r\n", "*2\r\n$3\r\none\r\n,1\r\n", ["member", "score"], [["one", "1"]]),
        ("ZSCORE z one", "$1\r\n1\r\n", ",1\r\n", ["value"], [["1"]]),
        ("SMEMBERS s", "*2\r\n$1\r\na\r\n$1\r\nb\r\n", "~2\r\n$1\r\na\r\n$1\r\nb\r\n", ["value"], [["a"], ["b"]]),
        ("GET missing", "$-1\r\n", "_\r\n", ["value"], [[nil]]),
        ("SCAN 0", "*2\r\n$2\r\n17\r\n*2\r\n$6\r\nkey:12\r\n$5\r\nkey:8\r\n", "*2\r\n$2\r\n17\r\n*2\r\n$6\r\nkey:12\r\n$5\r\nkey:8\r\n",
         ["key"], [["key:12"], ["key:8"]]),
        ("HSCAN h 0", "*2\r\n$1\r\n0\r\n*2\r\n$1\r\nf\r\n$1\r\nv\r\n", "*2\r\n$1\r\n0\r\n*2\r\n$1\r\nf\r\n$1\r\nv\r\n", ["field", "value"], [["f", "v"]]),
        ("XRANGE s - +", "*1\r\n*2\r\n$15\r\n1526985054069-0\r\n*4\r\n$4\r\nname\r\n$3\r\nAna\r\n$3\r\nage\r\n$2\r\n36\r\n",
         "*1\r\n*2\r\n$15\r\n1526985054069-0\r\n*4\r\n$4\r\nname\r\n$3\r\nAna\r\n$3\r\nage\r\n$2\r\n36\r\n",
         ["id", "fields"], [["1526985054069-0", #"{"name":"Ana","age":"36"}"#]]),
        ("XREAD STREAMS s 0", "*1\r\n*2\r\n$1\r\ns\r\n*1\r\n*2\r\n$3\r\n1-0\r\n*2\r\n$1\r\na\r\n$1\r\nb\r\n",
         "%1\r\n$1\r\ns\r\n*1\r\n*2\r\n$3\r\n1-0\r\n*2\r\n$1\r\na\r\n$1\r\nb\r\n", ["stream", "id", "fields"], [["s", "1-0", #"{"a":"b"}"#]]),
        ("INFO server", "$31\r\n# Server\r\nredis_version:7.4.0\r\n\r\n", "=35\r\ntxt:# Server\r\nredis_version:7.4.0\r\n\r\n",
         ["section", "field", "value"], [["Server", "redis_version", "7.4.0"]]),
        ("GEOPOS g a b", "*2\r\n*2\r\n$2\r\n13\r\n$2\r\n38\r\n*-1\r\n", "*2\r\n*2\r\n,13\r\n,38\r\n_\r\n", ["value"], nil),
    ] as [(String, String, String, [String], [[String?]]?)])
    func `Lays out replies as grids`(command: String, resp2: String, resp3: String, columns: [String], rows: [[String?]]?) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let name = String(command.prefix { $0 != " " })
        for reply in [resp2, resp3] {
            server.on(name, reply: reply)
            let result = try await session.run(command)
            #expect(result.names == columns)
            if let rows { #expect(result.texts == rows) }
            #expect(!result.isTruncated)
        }
    }

    @Test func `Types follow the reply`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        func value(_ reply: String) async throws -> (DBValue?, ValueKind?) {
            server.on("GET", reply: reply)
            let result = try await session.run("GET k")
            return (result.rows.first?.first, result.columns.first?.kind)
        }
        #expect(try await value(":-5\r\n") == (.int(-5), .integer))
        #expect(try await value("#t\r\n") == (.bool(true), .boolean))
        #expect(try await value(",1.10\r\n") == (.decimal("1.10"), .decimal))
        #expect(try await value(",0x10\r\n") == (.text("0x10"), .text))
        #expect(try await value(",-inf\r\n") == (.text("-inf"), .text))
        #expect(try await value("(3492890328409238509324850943850943825024385\r\n")
            == (.decimal("3492890328409238509324850943850943825024385"), .decimal))
        #expect(try await value("$6\r\n\u{FEFF}abc\r\n") == (.text("\u{FEFF}abc"), .text))
        #expect(try await value("$3\r\na\0b\r\n") == (.bytes(Data([0x61, 0, 0x62])), .binary))
        #expect(try await value("*2\r\n:1\r\n%1\r\n+a\r\n*2\r\n_\r\n#f\r\n") == (.int(1), .text))
        server.on("GET", .raw(bytes("$3\r\n") + Data([0xFF, 0x00, 0x41]) + bytes("\r\n")))
        #expect(try await session.run("GET k").rows == [[.bytes(Data([0xFF, 0x00, 0x41]))]])
        server.on("GET", .raw(bytes("*1\r\n*3\r\n$2\r\n") + Data([0xC3, 0x28]) + bytes("\r\n$3\r\n\"\n\\\r\n,nan\r\n")))
        #expect(try await session.run("GET k").rows == [[.json(#"["\\xc3(","\"\n\\","nan"]"#.replacing("\n", with: #"\n"#))]])
    }

    @Test func `Status replies without data have no rows`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let saved = try await session.run("SET k v")
        #expect(saved.commandTag == "OK")
        #expect(saved.columns.isEmpty)
        #expect(try await session.run("TYPE k").texts == [["string"]])
        #expect(try await session.execute("  \n\n", options: ExecuteOptions()).isEmpty)
    }

    @Test func `Scans tell how to go on`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        for number in 0..<15 { server.keyspace.put("k\(number)", .string(Data())) }
        #expect(try await session.run("SCAN 0").notices == ["Next cursor: 10"])
        #expect(try await session.run("SCAN 10").notices == ["The scan is complete."])
    }

    /// The next cursor is past the elements that the row limit hides, so giving it would lose them.
    @Test func `A scan that shows only a part does not give a cursor that skips the rest`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        for number in 10..<30 { server.keyspace.put("k\(number)", .string(Data())) }
        let cut = try await session.run("SCAN 0 COUNT 15", rows: 5)
        #expect(cut.rows.count == 5)
        #expect(cut.isTruncated)
        #expect(cut.notices == ["This page has 15 elements, but the row limit is 5. To see the others, repeat the same cursor with a smaller COUNT or a higher row limit."])
        let last = try await session.run("SCAN 15 COUNT 15", rows: 4)
        #expect(last.notices == ["This page has 5 elements, but the row limit is 4. To see the others, repeat the same cursor with a smaller COUNT or a higher row limit."])
        // Doing what the notice says finds every key.
        var keys: [[String?]] = [], cursor = "0"
        for _ in 0..<10 {
            let page = try await session.run("SCAN \(cursor) COUNT 5", rows: 5)
            #expect(!page.isTruncated)
            keys += page.texts
            guard let next = page.notices.first?.split(separator: "Next cursor: ").first, page.notices != ["The scan is complete."] else { break }
            cursor = String(next)
        }
        #expect(keys == (10..<30).map { ["k\($0)"] })
    }

    /// "The server will usually return all the elements of small hashes and sets […] ignoring the COUNT option."
    @Test(arguments: ["HSCAN h 0", "SSCAN h 0", "ZSCAN h 0"])
    func `A small collection comes whole, so only the row limit can help`(command: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let items = (0..<60).map { "$2\r\n\($0 + 10)\r\n" }.joined()
        server.on(String(command.prefix(5)), reply: "*2\r\n$1\r\n0\r\n*60\r\n\(items)")
        let count = command.hasPrefix("S") ? 60 : 30
        let result = try await session.run(command, rows: 20)
        #expect(result.rows.count == 20)
        #expect(result.notices == ["This page has \(count) elements, but the row limit is 20. To see the others, repeat the same cursor with a higher row limit."])
        #expect(try await session.run(command, rows: count).notices == ["The scan is complete."])
    }

    // MARK: Several commands and errors

    @Test func `Runs one command per line and stops at the first error`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        #expect(try await session.execute("SET a 1\n\nGET a", options: ExecuteOptions()).map(\.texts) == [[], [["1"]]])
        let error = await failure { try await session.execute("SET b 2\nHGETALL b\nSET c 3", options: ExecuteOptions()) }
        #expect(error?.serverError == ServerError(message: "Operation against a key holding the wrong kind of value", code: "WRONGTYPE", position: 8))
        #expect(server.keyspace["b"] != nil)
        #expect(server.keyspace["c"] == nil)
        #expect(await session.isAlive)
        #expect(await failure { try await session.run("GET \"a") } == .syntax(message: "This quote is never closed.", position: 4))
    }

    @Test func `Unknown commands are server errors that do not repeat the arguments`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        let error = await failure { try await session.run("ATUH secret-word") }
        #expect(error?.serverError?.code == "ERR")
        #expect(error?.message.contains("secret-word") == false)
        server.on("GET", reply: "-MOVED 3999 127.0.0.1:6381\r\n")
        #expect(await failure { try await session.run("GET x") }?.serverError?.hint != nil)
    }

    @Test(arguments: [
        "SUBSCRIBE a", "psubscribe a*", "SSUBSCRIBE a", "UNSUBSCRIBE", "MONITOR", "SYNC", "PSYNC ? -1", "QUIT", "RESET", "CLIENT REPLY OFF",
        "client reply skip", "BLPOP q 0", "BRPOP q 0.0", "BLPOP q 0.0001", "BLMOVE a b LEFT RIGHT 0", "BRPOPLPUSH a b 0", "BZPOPMIN z 0", "BZPOPMAX z 0",
        "BLMPOP 0 1 q LEFT", "BZMPOP 0 1 z MIN", "WAIT 1 0", "WAITAOF 1 1 0", "XREAD BLOCK 0 STREAMS s $", "XREAD COUNT 5 BLOCK 0 STREAMS s $",
        "XREADGROUP GROUP g c BLOCK 0 STREAMS s >",
    ])
    func `Refuses commands that would take over the connection`(command: String) async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.clearLog()
        #expect(await failure { try await session.execute("SET a 1\n\(command)", options: ExecuteOptions()) }?.isUnsupported == true)
        #expect(server.log.isEmpty, "nothing may run, not even what comes before")
        #expect(await session.isAlive)
    }

    @Test func `Blocking commands with a timeout run`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        #expect(try await session.run("BLPOP q 0.1").texts == [[nil]])
        server.on("XREAD", reply: "*-1\r\n")
        _ = try await session.run("XREAD COUNT 1 STREAMS BLOCK 0")
        #expect(server.names.contains("XREAD"), "a stream may be called BLOCK")
    }

    // MARK: Large replies

    @Test(arguments: [true, false])
    func `Stops at the row limit and goes on with the next command`(isRESP3: Bool) async throws {
        let server = try await FakeRedis(.init(version: isRESP3 ? "7.4.0" : "5.0.14"))
        server.keyspace.put("l", .list((0..<50_000).map { bytes("item \($0)") }))
        server.keyspace.put("h", .hash((0..<500).map { (bytes("f\($0)"), bytes("v\($0)")) }))
        server.keyspace.put("z", .zset((0..<500).map { (bytes("m\($0)"), "\($0)") }))
        server.keyspace.put("s", .set((0..<500).map { bytes("m\($0)") }))
        server.keyspace.put("other", .string(bytes("intact")))
        let session = try await server.connect()
        let list = try await session.run("LRANGE l 0 -1", rows: 3)
        #expect(list.texts == [["item 0"], ["item 1"], ["item 2"]])
        let hash = try await session.run("HGETALL h", rows: 2)
        #expect(hash.texts == [["f0", "v0"], ["f1", "v1"]])
        let sorted = try await session.run("ZRANGE z 0 -1 WITHSCORES", rows: 2)
        #expect(sorted.texts == [["m0", "0"], ["m1", "1"]])
        let set = try await session.run("SMEMBERS s", rows: 1)
        #expect(set.texts == [["m0"]])
        for result in [list, hash, sorted, set] {
            #expect(result.isTruncated)
            #expect(result.notices.isEmpty, "a small reply is not too large")
        }
        #expect(try await session.run("GET other", rows: 3).texts == [["intact"]])
        #expect(try await session.run("LRANGE l 0 2", rows: 3).isTruncated == false)
        #expect(server.connectionCount == 1)
    }

    /// Past some size, dropping the connection is cheaper than reading what nobody wants.
    @Test func `A very long rest of a reply does not have to be read`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect(database: "2")
        // Announces more than it sends, so reading to the end would never finish.
        var reply = bytes("*3\r\n$5\r\nfirst\r\n$100000000\r\n")
        reply.append(Data(count: 70 << 20))
        server.on("LRANGE", .raw(reply))
        let result = try await session.run("LRANGE l 0 -1", rows: 1, timeout: .seconds(30))
        #expect(result.texts == [["first"]])
        #expect(result.isTruncated)
        #expect(result.notices.isEmpty)
        server.on("LRANGE", nil)
        _ = try await session.run("SET k v")
        #expect(server.keyspace["k", 2] != nil, "reconnects to the same database")
    }

    @Test func `An element over the memory limit cuts the reply and says so`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("LRANGE", .raw(bytes("*3\r\n$5\r\nfirst\r\n$200000000\r\n") + Data(count: 70 << 20)))
        let result = try await session.run("LRANGE l 0 -1", rows: 10, timeout: .seconds(30))
        #expect(result.texts == [["first"]])
        #expect(result.isTruncated)
        #expect(result.notices == ["The reply was cut at 128 MB."])
    }

    /// Only the cursor of such a page fits, and it is already past the elements.
    @Test func `A page of a scan over the memory limit does not show its cursor`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("HSCAN", .raw(bytes("*2\r\n$2\r\n17\r\n*2\r\n$1\r\nf\r\n$200000000\r\n") + Data(count: 70 << 20)))
        let result = try await session.run("HSCAN h 0", rows: 10, timeout: .seconds(30))
        #expect(result.names == ["field", "value"])
        #expect(result.rows.isEmpty)
        #expect(result.isTruncated)
        #expect(result.notices == ["This page is larger than 128 MB, so it is not shown. Repeat the same cursor with a smaller COUNT."])
    }

    @Test func `A single value over the memory limit is an error`() async throws {
        let server = try await FakeRedis()
        let session = try await server.connect()
        server.on("GET", .raw(bytes("$200000000\r\n") + Data(count: 70 << 20)))
        #expect(await failure { try await session.run("GET big", timeout: .seconds(30)) }?.isUnsupported == true)
        #expect(try await session.run("PING").texts == [["PONG"]])
    }

    @Test func `A long result arrives whole without a limit`() async throws {
        let server = try await FakeRedis()
        server.keyspace.put("l", .list((0..<100_000).map { bytes("item \($0)") }))
        let session = try await server.connect()
        let start = ContinuousClock.now
        let result = try await session.run("LRANGE l 0 -1")
        #expect(result.rows.count == 100_000)
        #expect(result.rows.last == [.text("item 99999")])
        #expect(start.duration(to: .now) < .seconds(20))
    }
}
