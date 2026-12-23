import DBCore
@testable import DBRedis
import Foundation
import Testing

/// Every kind of reply of the protocol. The ones marked "R" were copied from
/// https://github.com/redis/redis-specifications/blob/master/protocol/RESP3.md, and the others have values of our own.
private let documented: [(source: String, wire: String, value: RESPValue)] = [
    ("simple string", "+READY\r\n", .status("READY")),
    ("integer", ":-7042\r\n", .integer(-7042)),
    ("bulk string", "$6\r\norders\r\n", .string(bytes("orders"))),
    ("empty string", "$0\r\n\r\n", .string(Data())),
    ("null string", "$-1\r\n", .null),
    ("empty array", "*0\r\n", .list([])),
    ("array", "*2\r\n$3\r\nana\r\n$4\r\nluis\r\n", .list([.string(bytes("ana")), .string(bytes("luis"))])),
    ("array of several types", "*3\r\n:40\r\n$2\r\nok\r\n:-1\r\n", .list([.integer(40), .string(bytes("ok")), .integer(-1)])),
    ("nested array with an error", "*2\r\n*2\r\n:8\r\n:9\r\n*2\r\n+Queued\r\n-LOADING wait\r\n",
     .list([.list([.integer(8), .integer(9)]), .list([.status("Queued"), .error(RedisError(bytes("LOADING wait")))])])),
    ("null array", "*-1\r\n", .null),
    ("array with a null", "*3\r\n$1\r\na\r\n$-1\r\n$1\r\nb\r\n", .list([.string(bytes("a")), .null, .string(bytes("b"))])),
    ("null", "_\r\n", .null),
    ("boolean", "#t\r\n", .bool(true)),
    ("double", ",-20.75\r\n", .double("-20.75")),
    ("integral double", ",64\r\n", .double("64")),
    ("infinity", ",inf\r\n", .double("inf")),
    ("negative infinity", ",-inf\r\n", .double("-inf")),
    ("not a number", ",nan\r\n", .double("nan")),
    ("big number", "(-170141183460469231731687303715884105729\r\n", .bigNumber("-170141183460469231731687303715884105729")),
    ("bulk error", "!18\r\nBUSY try it later.\r\n", .error(RedisError(bytes("BUSY try it later.")))),
    ("verbatim string", "=11\r\nmkd:# Title\r\n", .string(bytes("# Title"))),
    ("map", "%2\r\n+used\r\n:12\r\n+free\r\n:88\r\n", .map([.status("used"), .integer(12), .status("free"), .integer(88)])),
    ("attributes before a reply", "|1\r\n+hits\r\n%1\r\n$1\r\nk\r\n,0.5\r\n*2\r\n:31\r\n:32\r\n", .list([.integer(31), .integer(32)])),
    ("attributes inside a reply", "*3\r\n:5\r\n:6\r\n|1\r\n+age\r\n:60\r\n:7\r\n", .list([.integer(5), .integer(6), .integer(7)])),
    ("streamed string in two parts", "$?\r\n;3\r\nped\r\n;4\r\nidos\r\n;0\r\n", .string(bytes("pedidos"))),
    ("streamed array", "*?\r\n:21\r\n:22\r\n.\r\n", .list([.integer(21), .integer(22)])),
    ("R: blob string", "$11\r\nhello world\r\n", .string(bytes("hello world"))),
    ("R: nested array", "*2\r\n*3\r\n:1\r\n$5\r\nhello\r\n:2\r\n#f\r\n",
     .list([.list([.integer(1), .string(bytes("hello")), .integer(2)]), .bool(false)])),
    ("R: set", "~5\r\n+orange\r\n+apple\r\n#t\r\n:100\r\n:999\r\n",
     .list([.status("orange"), .status("apple"), .bool(true), .integer(100), .integer(999)])),
    ("R: streamed string", "$?\r\n;4\r\nHell\r\n;5\r\no wor\r\n;1\r\nd\r\n;0\r\n", .string(bytes("Hello word"))),
    ("R: streamed map", "%?\r\n+a\r\n:1\r\n+b\r\n:2\r\n.\r\n", .map([.status("a"), .integer(1), .status("b"), .integer(2)])),
]

/// Decodes one reply that arrives in pieces of `size` bytes. `nil` when it is not complete.
private func decode(_ wire: Data, pieces size: Int = .max, rowLimit: Int? = nil, byteLimit: Int = ReplyBuilder.maximumBytes) throws -> RedisReply? {
    var parser = RESPParser(maximumStringLength: byteLimit)
    var builder = ReplyBuilder(rowLimit: rowLimit, byteLimit: byteLimit)
    var rest = wire
    while true {
        while let token = try parser.next() {
            if let reply = builder.add(token) { return reply }
            parser.isDiscarding = builder.isDiscarding
        }
        guard !rest.isEmpty else { return nil }
        parser.append(Data(rest.prefix(size)))
        rest = Data(rest.dropFirst(size))
    }
}

@Suite("RESP decoding")
struct RESPParserTests {
    @Test(arguments: documented.indices)
    func `Documented replies, whole and split at every point`(index: Int) throws {
        let (source, wire, value) = documented[index]
        for size in [Int.max, 1, 2, 3, 7] {
            #expect(try decode(bytes(wire), pieces: size) == RedisReply(value: value), "\(source), pieces of \(size)")
        }
        #expect(try decode(bytes(wire).dropLast()) == nil, "\(source), incomplete")
    }

    @Test func `The error prefix becomes the code`() throws {
        guard case .error(let wrongType) = try decode(bytes("-WRONGTYPE This key has a list\r\n"))?.value,
              case .error(let unknown) = try decode(bytes("-ERR unknown command 'nope'\r\n"))?.value else {
            Issue.record("expected errors")
            return
        }
        #expect(wrongType.code == "WRONGTYPE")
        #expect(wrongType.message == "This key has a list")
        #expect(unknown.code == "ERR")
        #expect(unknown.isCommandUnavailable)
        #expect(!wrongType.isCommandUnavailable)
    }

    @Test func `Error text never repeats the arguments of an unknown command`() {
        let error = RedisError(bytes("ERR unknown command 'AUTH', with args beginning with: 'admin' 'hunter2' "))
        #expect(error.message == "unknown command 'AUTH'")
    }

    @Test(arguments: [
        "HTTP/1.1 400 Bad Request\r\n", "\r\n", "+OK\n", ":\r\n", ":12a\r\n", ":9223372036854775808\r\n", "$-2\r\n", "$+5\r\nhello\r\n",
        "$5\r\nhello!\r\n", "$99999999999999999999\r\n", "$x\r\n", "*-2\r\n", "*1e3\r\n", "%999999999999999999\r\n:1\r\n.\r\n", "#x\r\n", "#\r\n", "_x\r\n",
        ",abc\r\n", "(12.5\r\n", "(\r\n", "=2\r\nab\r\n", "=5\r\nabcde\r\n", ".\r\n", "*2\r\n:1\r\n.\r\n", "%?\r\n+a\r\n.\r\n", ";3\r\nabc\r\n", "$?\r\n+OK\r\n",
        "*1\r\n>1\r\n+x\r\n", "|?\r\n",
    ])
    func `Malformed replies are refused`(wire: String) {
        for size in [Int.max, 1] {
            #expect { try decode(bytes(wire), pieces: size) } throws: { ($0 as? DBError)?.isProtocolViolation == true }
        }
    }

    @Test func `Depth, line length and announced sizes are bounded`() throws {
        let deep = String(repeating: "*1\r\n", count: RESPParser.maximumDepth)
        #expect(try decode(bytes(deep + ":1\r\n")) != nil)
        #expect(throws: DBError.self) { try decode(bytes("*1\r\n" + deep + ":1\r\n")) }
        #expect(throws: DBError.self) { try decode(Data(repeating: 0x2B, count: RESPParser.maximumLineLength + 2)) }
        // Announcing a size takes no memory: nothing arrived yet.
        #expect(try decode(bytes("$100000000000\r\nabc")) == nil)
        #expect(try decode(bytes("*100000000000000000\r\n:1\r\n")) == nil)
    }

    @Test func `A long line in single bytes is not searched again from the start`() throws {
        let line = Data("+".utf8) + Data(repeating: 0x61, count: 60_000) + Data("\r\n".utf8)
        let start = ContinuousClock.now
        #expect(try decode(line, pieces: 1) != nil)
        #expect(start.duration(to: .now) < .seconds(10))
    }

    // MARK: Limits of what is kept

    @Test func `The row limit cuts the outermost level only`() throws {
        let wire = bytes("*4\r\n*2\r\n:1\r\n:2\r\n*2\r\n:3\r\n:4\r\n*1\r\n$3\r\nabc\r\n:9\r\n")
        for size in [Int.max, 1] {
            #expect(try decode(wire, pieces: size, rowLimit: 2)
                == RedisReply(value: .list([.list([.integer(1), .integer(2)]), .list([.integer(3), .integer(4)])]), cut: .rows))
        }
        #expect(try decode(wire, rowLimit: 4)?.cut == nil)
        #expect(try decode(bytes("%2\r\n+a\r\n:1\r\n+b\r\n:2\r\n"), rowLimit: 1) == RedisReply(value: .map([.status("a"), .integer(1)]), cut: .rows))
    }

    /// Strings past the last row are skipped, not kept, which must not look like a lack of memory.
    @Test(arguments: [0, 1, 2])
    func `Strings past the row limit are extra rows, not a lack of memory`(limit: Int) throws {
        let long = String(repeating: "x", count: 300)
        let wire = bytes("*4\r\n$1\r\na\r\n$1\r\nb\r\n$1\r\nc\r\n$300\r\n\(long)\r\n")
        let kept = [RESPValue.string(bytes("a")), .string(bytes("b"))].prefix(limit)
        for size in [Int.max, 1] {
            #expect(try decode(wire, pieces: size, rowLimit: limit, byteLimit: 200) == RedisReply(value: .list(Array(kept)), cut: .rows))
        }
        #expect(try decode(wire, rowLimit: 4)?.cut == nil)
        #expect(try decode(wire, rowLimit: 4, byteLimit: 200)?.cut == .memory)
    }

    /// The link stops reading when the rest is too long, and the reason depends on what was arriving.
    @Test func `An abandoned reply tells why it was cut`() {
        func abandon(rowLimit: Int?, _ tokens: [RESPParser.Token]) -> RedisReply {
            var builder = ReplyBuilder(rowLimit: rowLimit)
            for token in tokens { #expect(builder.add(token) == nil) }
            return builder.abandon()
        }
        let list = [RESPParser.Token.open(.list), .value(.integer(1))]
        #expect(abandon(rowLimit: 1, list) == RedisReply(value: .list([.integer(1)]), cut: .rows))
        #expect(abandon(rowLimit: 2, list) == RedisReply(value: .list([.integer(1)]), cut: .memory))
        #expect(abandon(rowLimit: nil, list + [.open(.list), .value(.integer(2))]) == RedisReply(value: .list([.integer(1)]), cut: .memory))
        #expect(abandon(rowLimit: nil, [.open(.list)]).cut == .everything)
    }

    @Test func `The memory limit keeps the elements that fit`() throws {
        let wire = bytes("*3\r\n$4\r\nabcd\r\n*2\r\n$4\r\nabcd\r\n$90\r\n" + String(repeating: "x", count: 90) + "\r\n:3\r\n")
        for size in [Int.max, 1] {
            #expect(try decode(wire, pieces: size, byteLimit: 200) == RedisReply(value: .list([.string(bytes("abcd"))]), cut: .memory))
        }
    }

    @Test func `A reply without one element that fits is reported, not returned`() throws {
        let long = "$300\r\n" + String(repeating: "x", count: 300) + "\r\n"
        for wire in [long, "*1\r\n" + long, "*2\r\n*1\r\n" + long + ":1\r\n", "$?\r\n;300\r\n" + String(repeating: "x", count: 300) + "\r\n;0\r\n"] {
            let reply = try #require(try decode(bytes(wire), byteLimit: 200))
            #expect(reply.cut == .everything)
            #expect(throws: DBError.self) { try reply.get() }
        }
    }

    @Test func `Empty nested arrays count as memory`() throws {
        let wire = bytes("*100\r\n" + String(repeating: "*0\r\n", count: 100))
        #expect(try decode(wire, byteLimit: 480)?.value == .list(Array(repeating: .list([]), count: 10)))
    }

    // MARK: Hostile input

    @Test func `Random and damaged input neither crashes nor hangs`() {
        var random = SeededRandom(seed: 0xDB_5E55)
        let alphabet = Array("+-:$*%~|>=!,(#_;.?0123456789\r\n\r\n\r\nabct:".utf8)
        for _ in 0..<20_000 {
            var wire: Data
            if Bool.random(using: &random), let sample = documented.randomElement(using: &random) {
                wire = bytes(sample.wire)
                for _ in 0..<Int.random(in: 1...3, using: &random) {
                    wire[Int.random(in: 0..<wire.count, using: &random)] = alphabet.randomElement(using: &random) ?? 0
                }
            } else {
                wire = Data((0..<Int.random(in: 1...40, using: &random)).map { _ in alphabet.randomElement(using: &random) ?? 0 })
            }
            let whole = Result { try decode(wire, rowLimit: 3, byteLimit: 400) }
            let split = Result { try decode(wire, pieces: 1, rowLimit: 3, byteLimit: 400) }
            // The way bytes arrive must not change the meaning.
            switch (whole, split) {
            case (.success(let left), .success(let right)): #expect(left == right, "\(wire as NSData)")
            case (.failure, .failure): break
            default: Issue.record("whole and split disagree: \(wire as NSData)")
            }
        }
    }
}

struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("RESP decoding, long strings in parts")
struct RESPPartsTests {
    /// Feeds the parser in pieces and returns its tokens, with the size of the largest part.
    private func tokens(_ wire: Data, pieces size: Int, isSplitting: Bool = true) throws -> [RESPParser.Token] {
        var parser = RESPParser(maximumStringLength: 100_000)
        parser.isSplitting = isSplitting
        var tokens: [RESPParser.Token] = []
        for start in stride(from: 0, to: wire.count, by: size) {
            parser.append(Data(wire[start..<min(start + size, wire.count)]))
            while let token = try parser.next() { tokens.append(token) }
        }
        return tokens
    }

    private let long = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    private func bulk(_ data: Data) -> Data { bytes("$\(data.count)\r\n") + data + bytes("\r\n") }

    @Test(arguments: [1000, 65_537, 199_999, 200_009, 200_010, 200_011, .max / 2])
    func `They come out as they arrive, whatever their length`(size: Int) throws {
        let short = Data(repeating: 1, count: RESPParser.maximumWholeString)
        let tokens = try tokens(bytes("*3\r\n") + bulk(short) + bulk(long) + bytes(":5\r\n") + bulk(long), pieces: size)
        #expect(tokens.first == .open(.list))
        #expect(tokens[1] == .value(.string(short)), "short ones stay whole")
        var strings: [Data] = [Data()]
        for case .part(let part, let remaining) in tokens {
            #expect(!part.isEmpty && part.count <= size)
            strings[strings.count - 1].append(part)
            #expect(remaining == long.count - (strings.last?.count ?? 0))
            if remaining == 0 { strings.append(Data()) }
        }
        #expect(strings == [long, long, Data()])
        #expect(tokens.filter { $0 == .value(.integer(5)) }.count == 1)
        #expect(tokens.filter { $0 == .close }.count == 1)
    }

    @Test func `Without splitting, the limit is the same as ever`() throws {
        #expect(try tokens(bulk(long), pieces: 1000, isSplitting: false) == [.skipped(length: long.count)])
    }

    @Test func `A string longer than announced is an error`() throws {
        for size in [1000, 100_000, 300_000] {
            #expect(throws: DBError.self) { try tokens(bytes("$199999\r\n") + long + bytes("\r\n"), pieces: size) }
        }
    }
}
