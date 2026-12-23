import DBCore
@testable import DBMemcached
import Foundation
import Synchronization
import Testing

private extension MemcachedSession {
    /// Asks before every command, and does not wait long for the answer.
    func distrustConnection() { (idleLimit, probeLimit) = (.zero, .milliseconds(300)) }
}

/// A connection that died while it was idle, as after the Mac sleeps.
@Suite(.timeLimit(.minutes(1)))
struct IdleConnectionTests {
    /// The first connection answers only the first `version`.
    private final class SilentServer: Sendable {
        let received = Mutex<[String]>([])
        private let listener = Mutex<LoopbackServer?>(nil)
        var server: LoopbackServer { listener.withLock { $0! } }

        init() async throws {
            let server = try await LoopbackServer { [weak self] peer, index in
                var count = 0
                while case let data = try await peer.receive(), !data.isEmpty {
                    let line = String(decoding: data.prefix { $0 != 0x0D }, as: UTF8.self)
                    self?.received.withLock { $0.append("\(index): \(line)") }
                    count += 1
                    if index == 0, count > 1 { continue }
                    try await peer.send(Data((line == "version" ? "VERSION 1.6.21\r\n" : line.hasPrefix("set") ? "STORED\r\n" : "END\r\n").utf8))
                }
            }
            listener.withLock { $0 = server }
        }
    }

    @Test func aCommandNeverGoesThroughTheDeadConnection() async throws {
        let silent = try await SilentServer()
        let session = try await MemcachedSession.open(silent.server.endpoint)
        await session.distrustConnection()
        #expect(try await session.run("set a 0 0 \"x\"", timeout: nil).commandTag == "STORED")
        #expect(silent.received.withLock { $0 } == ["0: version", "0: version", "1: version", "1: set a 0 0 1"])
        #expect(try await session.readKey(Data("a".utf8), limit: 10) == nil)
        #expect(silent.server.connectionCount == 2)
    }

    @Test func aWorkingConnectionStays() async throws {
        let fake = try await FakeMemcached()
        let session = try await MemcachedSession.open(fake.server.endpoint)
        await session.distrustConnection()
        for _ in 0..<3 { _ = try await session.run("get a") }
        #expect(fake.server.connectionCount == 1)
    }

    @Test func nobodyAsksWhileTheConnectionIsInUse() async throws {
        let scripted = try await ScriptedServer(reply: "END\r\n")
        let session = try await MemcachedSession.open(scripted.endpoint)
        for _ in 0..<3 { _ = try await session.run("get a") }
        #expect(scripted.received == "get a\r\nget a\r\nget a\r\n")
        #expect(await [session.idleLimit, session.probeLimit] == [.seconds(30), .seconds(5)])
    }

    /// Agents get a new session for each request, so theirs does not come back.
    @Test func anAgentSessionFailsAtOnce() async throws {
        let silent = try await SilentServer()
        let session = try await MemcachedSession.open(silent.server.endpoint, purpose: .agent(readOnly: false))
        await session.distrustConnection()
        #expect(await failure { try await session.run("get a") }?.kind == "connection")
        #expect(silent.server.connectionCount == 1)
    }
}
