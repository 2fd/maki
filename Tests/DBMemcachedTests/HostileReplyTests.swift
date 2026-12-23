import DBCore
import DBMemcached
import Foundation
import Testing

/// Replies that break the protocol close the connection: its next bytes could be taken as the reply to another command.
@Suite(.timeLimit(.minutes(1))) struct HostileReplyTests {
    private static let huge = String(repeating: "9", count: 30)

    @Test(arguments: [
        ("get a", "VALUE a 0 -1\r\n"), ("get a", "VALUE a 0 \(huge)\r\n"), ("get a", "VALUE a 0 9223372036854775807\r\n"),
        ("get a", "VALUE a 0 99999999\r\n"), ("get a", "VALUE a 0 +1\r\n1\r\nEND\r\n"), ("get a", "VALUE a 0 1 \r\n1\r\nEND\r\n"),
        ("get a", "VALUE a 0 1\r\n12\r\nEND\r\n"), ("get a", "VALUE a 0 2\r\n1\r\nEND\r\n"), ("get a", "VALUE b 0 1\r\n1\r\nEND\r\n"),
        ("get a", "VALUE a 0 1\r\n1\r\nVALUE a 0 1\r\n1\r\nEND\r\n"), ("get a", "VALUE a \(huge) 1\r\n1\r\nEND\r\n"), ("get a", "VALUE\r\n"),
        ("gets a", "VALUE a 0 1\r\n1\r\nEND\r\n"), ("gets a", "VALUE a 0 1 x\r\n1\r\nEND\r\n"), ("get a", "STORED\r\n"), ("get a", "\r\n"),
        ("get a", "ERRORS\r\n"), ("get a", String(repeating: "x", count: 100_000)),
        ("set a 0 0 \"1\"", "OK\r\n"), ("set a 0 0 \"1\"", "STORED \r\n"), ("delete a", "stored\r\n"), ("incr a 1", "-1\r\n"), ("incr a 1", "\(huge)\r\n"),
        ("incr a 1", " 1\r\n"), ("version", "VERSIONS\r\n"), ("version", "-ERR unknown command 'version'\r\n"),
        ("stats", "STAT\r\n"), ("stats", "STAT a 1\r\nOK\r\n"), ("stats", "VALUE a 0 1\r\n"),
        ("lru_crawler metadump all", "key=a exp=-1\nEND\r\nkey=b\n"), ("lru_crawler metadump all", "key=a\nOK\n"),
        ("lru_crawler metadump all", "mg a\n"), ("lru_crawler metadump all", "key=" + String(repeating: "x", count: 400_000)),
        ("mg a v", "VA\r\n"), ("mg a v", "VA -1\r\n"), ("mg a v", "VA \(huge)\r\n"), ("mg a v", "VA 1\r\n123\r\n"), ("mg a v", "XX\r\n"), ("mg a", "MN\r\n"),
        ("me a", "ME\r\n"), ("mn", "ME a\r\n"), ("mn", "\r\n"),
    ]) func closesTheConnection(command: String, reply: String) async throws {
        let server = try await ScriptedServer(reply: reply)
        let session = try await MemcachedSession.open(server.endpoint, purpose: .agent(readOnly: false))
        let error = await failure { try await session.run(command) }
        #expect(error?.kind == "protocolViolation", "\(String(describing: error))")
        #expect(await !session.isAlive)
        #expect(await failure { try await session.run(command) } == .connection("The connection with the server was lost."))
        #expect(server.connectionCount == 1)
    }

    /// `noreply` answers that arrive late, or a server that talks too much, must not be read as the next reply.
    @Test func interactiveSessionsStartAgainAfterAProtocolError() async throws {
        let server = try await ScriptedServer(reply: "what?\r\n")
        let session = try await MemcachedSession.open(server.endpoint)
        #expect(await failure { try await session.run("get a") }?.kind == "protocolViolation")
        #expect(await !session.isAlive)
        #expect(await failure { try await session.run("get a") }?.kind == "protocolViolation")
        #expect(server.connectionCount == 2)
    }

    @Test func errorsDoNotShowStoredData() async throws {
        let server = try await ScriptedServer(reply: "junk hunter2\r\n")
        let session = try await MemcachedSession.open(server.endpoint)
        let error = try #require(await failure { try await session.run("get a") })
        #expect(!String(describing: error).contains("hunter2") && error.localizedDescription.contains("junk"))
    }

    @Test func boundsTheColumnsOfAKeyList() async throws {
        let fields = (0..<5_000).map { "f\($0)=1" }.joined(separator: " ")
        let server = try await ScriptedServer(reply: "key=a \(fields)\nkey=b\nkey=c \(fields)\nEND\r\n")
        let session = try await MemcachedSession.open(server.endpoint)
        let result = try await session.run("lru_crawler metadump all")
        #expect(result.columns.count == 64)
        #expect(result.rows.count == 3 && result.rows.allSatisfy { $0.count == 64 })
    }

    /// Damaged replies end in a result or a `DBError`, never in a crash or a wait.
    @Test func survivesDamagedReplies() async throws {
        let samples: [(command: String, reply: String)] = [
            ("gets a b", "VALUE a 0 3 5\r\nabc\r\nVALUE b 1 2 6\r\nhi\r\nEND\r\n"), ("stats", "STAT a 1\r\nPREFIX foo get 0\r\nITEM a [1 b; 0 s]\r\nEND\r\n"),
            ("lru_crawler metadump all", "key=a%20 exp=-1 size=5 \nkey=b%zz exp=5\nEND\r\n"), ("mg a v t", "VA 2 t30 W kabc\r\nhi\r\n"),
            ("me a", "ME a exp=1 la=2\r\n"), ("incr a 1", "123\r\n"), ("set a 0 0 \"1\"", "STORED\r\n"), ("version", "VERSION 1.6.21\r\n"),
        ]
        var random = SplitMix(seed: 20_261_221)
        for round in 0..<250 {
            let sample = samples[round % samples.count]
            var reply = Data(sample.reply.utf8)
            for _ in 0..<Int.random(in: 1...3, using: &random) where !reply.isEmpty {
                let index = reply.indices.randomElement(using: &random) ?? 0
                switch Int.random(in: 0..<4, using: &random) {
                case 0: reply[index] = UInt8.random(in: 0...255, using: &random)
                case 1: reply.removeSubrange(index...)
                case 2: reply.insert(contentsOf: [0x0D, 0x0A, 0x20, 0x39].shuffled(using: &random), at: index)
                default: reply.remove(at: index)
                }
                reply = Data(reply)
            }
            let server = try await ScriptedServer(reply: reply, thenCloses: true)
            let session = try await MemcachedSession.open(server.endpoint)
            do {
                let result = try await session.run(sample.command, timeout: .seconds(5))
                #expect(result.rows.allSatisfy { $0.count == result.columns.count })
            } catch let error as DBError {
                #expect(!["timeout", "cancelled"].contains(error.kind), "\(reply.debugDescription): \(error)")
            }
            await session.close()
        }
    }
}

struct SplitMix: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
