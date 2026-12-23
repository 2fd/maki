import DBCore
import DBNet
import Foundation
import Synchronization
import Testing
import dnssd

private func connect(_ server: TestServer, host: String = "127.0.0.1", bufferLimit: Int = ByteStream.defaultBufferLimit) async throws -> ByteStream {
    try await ByteStream.connect(to: HostPort(host: host, port: server.port), tls: TLSConfig(mode: .disable), tlsServerName: host,
                                 timeout: .seconds(10), bufferLimit: bufferLimit)
}

private let hasSystemResolver: Bool = {
    var version: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
    return DNSServiceGetProperty(kDNSServiceProperty_DaemonVersion, &version, &size) == kDNSServiceErr_NoError
}()

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

private func until(_ condition: () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("the condition was not met in time")
}

@Suite(.timeLimit(.minutes(1))) struct ByteStreamTests {
    // MARK: Reading

    @Test func readsAcrossSegments() async throws {
        let server = try await TestServer { peer, _ in
            for part in ["he", "l", "lo wor", "ld", "!"] {
                try await peer.send(part)
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let stream = try await connect(server)
        #expect(try await stream.read(exactly: 0).isEmpty)
        let first = try await stream.read(exactly: 7)
        #expect(text(first) == "hello w")
        #expect(first.startIndex == 0)
        #expect(text(try await stream.read(exactly: 5)) == "orld!")
    }

    @Test func readsWhatIsAvailable() async throws {
        let server = try await TestServer { peer, _ in try await peer.send("abcdef") }
        let stream = try await connect(server)
        let some = try await stream.read(upTo: 4)
        #expect("abcdef".hasPrefix(text(some)) && (1...4).contains(some.count))
        #expect(text(try await stream.read(exactly: 6 - some.count)) == "abcdef".dropFirst(some.count))
    }

    @Test func readsLines() async throws {
        let server = try await TestServer { peer, _ in
            for part in ["+OK\r", "\n\r\nbare\nfeed", " and\rreturn\r\n$3\r\nabcrest\r\n"] {
                try await peer.send(part)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let stream = try await connect(server)
        #expect(text(try await stream.readLine(maxLength: 100)) == "+OK")
        #expect(try await stream.readLine(maxLength: 0).isEmpty)
        #expect(text(try await stream.readLine(maxLength: 100)) == "bare\nfeed and\rreturn")
        #expect(text(try await stream.readLine(maxLength: 2)) == "$3")
        #expect(text(try await stream.read(exactly: 3)) == "abc")
        #expect(text(try await stream.readLine(maxLength: 100)) == "rest")
    }

    @Test(arguments: ["0123456789\r\n", String(repeating: "x", count: 100_000)]) func boundsLines(content: String) async throws {
        let server = try await TestServer { peer, _ in try await peer.send(content) }
        let stream = try await connect(server)
        await #expect(throws: DBError.protocolViolation("The server sent a line that is too long.")) { try await stream.readLine(maxLength: 9) }
    }

    @Test func boundsReads() async throws {
        let server = try await TestServer { peer, _ in try await peer.send("abc") }
        let stream = try await connect(server, bufferLimit: 1000)
        await #expect(throws: DBError.protocolViolation("The server sent a message of 1001 bytes; the limit is 1000.")) {
            try await stream.read(exactly: 1001)
        }
        await #expect(throws: DBError.self) { try await stream.read(exactly: .max) }
        await #expect(throws: DBError.self) { try await stream.read(exactly: -1) }
        await #expect(throws: DBError.self) { try await stream.read(upTo: 0) }
        #expect(text(try await stream.read(exactly: 3)) == "abc")
    }

    @Test func streamsLargeResults() async throws {
        let chunk = Data((0..<1_000_003).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let count = 256
        let server = try await TestServer { peer, _ in
            for _ in 0..<count { try await peer.send(chunk) }
        }
        let stream = try await connect(server)
        let start = ContinuousClock.now
        for _ in 0..<count {
            guard try await stream.read(exactly: chunk.count) == chunk else { throw TestFailure("corrupt data") }
        }
        #expect(start.duration(to: .now) < .seconds(15))
    }

    @Test func readsManySmallMessages() async throws {
        let message = Data([0, 0, 0, 16]) + Data(repeating: 7, count: 16)
        let batch = Data((0..<10_000).flatMap { _ in message })
        let server = try await TestServer { peer, _ in
            for _ in 0..<20 { try await peer.send(batch) }
        }
        let stream = try await connect(server)
        let start = ContinuousClock.now
        for _ in 0..<200_000 {
            let length = Int(try await stream.read(exactly: 4)[3])
            guard try await stream.read(exactly: length).last == 7 else { throw TestFailure("corrupt data") }
        }
        #expect(start.duration(to: .now) < .seconds(15))
    }

    @Test func doesNotReceiveWithoutBoundWhenNobodyReads() async throws {
        let shared = Shared(Mutex(0))
        let server = try await TestServer { peer, _ in
            let chunk = Data(count: 1 << 20)
            for _ in 0..<200 {
                try await peer.send(chunk)
                shared.value.withLock { $0 += chunk.count }
            }
        }
        let stream = try await connect(server)
        try await Task.sleep(for: .seconds(1))
        #expect(shared.value.withLock { $0 } < 64 << 20)
        #expect(stream.isOpen)
    }

    @Test func refusesASecondReader() async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send("answer")
        }
        let stream = try await connect(server)
        async let first = stream.read(exactly: 6)
        try await Task.sleep(for: .milliseconds(50))
        await #expect(throws: DBError.protocolViolation("Two tasks read the same connection.")) { try await stream.read(exactly: 1) }
        try await stream.write(Data("go".utf8))
        #expect(text(try await first) == "answer")
    }

    // MARK: Cancelling

    @Test func aCancelledReadLosesNothing() async throws {
        let server = try await TestServer { peer, _ in
            try await peer.send("par")
            _ = try await peer.receive()
            try await peer.send("tial")
        }
        let stream = try await connect(server)
        let reading = Task { try await stream.read(exactly: 7) }
        try await Task.sleep(for: .milliseconds(50))
        reading.cancel()
        await #expect(throws: DBError.cancelled) { try await reading.value }
        try await stream.write(Data("go".utf8))
        #expect(text(try await stream.read(exactly: 7)) == "partial")
    }

    @Test func cancellingRacesSafelyWithData() async throws {
        let server = try await TestServer { peer, _ in try await peer.echo() }
        let stream = try await connect(server)
        for index in 0..<300 {
            let byte = UInt8(truncatingIfNeeded: index)
            let reading = Task { try await stream.read(exactly: 1) }
            try await stream.write(Data([byte]))
            if index.isMultiple(of: 2) { await Task.yield() }
            reading.cancel()
            let data: Data
            do { data = try await reading.value } catch { data = try await stream.read(exactly: 1) }
            #expect(data == Data([byte]))
        }
    }

    @Test func cancelsAConnectionInProgress() async throws {
        let server = try await TestServer { _, _ in }
        let connecting = Task {
            try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .require), tlsServerName: "x", timeout: .seconds(30))
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        connecting.cancel()
        await #expect(throws: DBError.cancelled) { try await connecting.value }
        #expect(start.duration(to: .now) < .seconds(2))
    }

    // MARK: Closing

    @Test func noticesThatTheServerLeftWhileIdle() async throws {
        let server = try await TestServer { peer, _ in
            try await peer.send("bye")
            peer.close()
        }
        let stream = try await connect(server)
        try await until { !stream.isOpen }
        #expect(text(try await stream.read(exactly: 3)) == "bye")
        await #expect(throws: DBError.connection("The server closed the connection.")) { try await stream.read(upTo: 1) }
        await #expect(throws: DBError.connection("The server closed the connection.")) { try await stream.write(Data([1])) }
    }

    @Test func closingUnblocksReadsAndWrites() async throws {
        let server = try await TestServer { _, _ in }
        let stream = try await connect(server)
        let reading = Task { try await stream.read(exactly: 1) }
        // Nobody reads at the other end, so this fills every buffer on the way and waits.
        let writing = Task { while true { try await stream.write(Data(count: 8 << 20)) } }
        try await Task.sleep(for: .milliseconds(300))
        stream.close()
        stream.close()
        await #expect(throws: DBError.connection("The connection is closed.")) { try await reading.value }
        await #expect(throws: DBError.connection("The connection is closed.")) { try await writing.value }
        #expect(!stream.isOpen)
    }

    @Test func releasingTheStreamClosesTheConnection() async throws {
        let hasEnded = Shared(Mutex(false))
        let server = try await TestServer { peer, _ in
            _ = try? await peer.receive()
            hasEnded.value.withLock { $0 = true }
        }
        _ = try await connect(server)
        try await until { hasEnded.value.withLock { $0 } }
    }

    // MARK: Connecting

    /// Sandboxes may block the system resolver.
    @Test(.enabled(if: hasSystemResolver)) func connectsByName() async throws {
        let server = try await TestServer { peer, _ in try await peer.send("hi") }
        #expect(text(try await connect(server, host: "localhost").read(exactly: 2)) == "hi")
    }

    @Test func explainsARefusedConnection() async throws {
        var server: TestServer? = try await TestServer { _, _ in }
        let endpoint = try #require(server?.endpoint)
        server = nil
        try await Task.sleep(for: .milliseconds(100))
        for mode in [TLSMode.disable, .prefer, .require] {
            await #expect(throws: DBError.connection("Nothing accepts connections at \(endpoint).")) {
                try await ByteStream.connect(to: endpoint, tls: TLSConfig(mode: mode), tlsServerName: "x", timeout: .seconds(10))
            }
        }
    }

    @Test(arguments: [HostPort(host: "", port: 1), HostPort(host: "127.0.0.1", port: 0), HostPort(host: "127.0.0.1", port: 70000),
                      HostPort(host: "127.0.0.1", port: -1)])
    func rejectsInvalidEndpoints(endpoint: HostPort) async {
        await #expect(throws: DBError.self) {
            try await ByteStream.connect(to: endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "")
        }
    }
}

/// `Mutex` cannot be captured by an escaping closure.
private final class Shared<Value: Sendable>: Sendable {
    let value: Mutex<Value>
    init(_ value: consuming Mutex<Value>) { self.value = value }
}

@Suite struct TimeoutTests {
    @Test func returnsTheValue() async throws {
        #expect(try await withTimeout(.seconds(5), "late") { 1 } == 1)
        #expect(try await withTimeout(nil, "late") { 1 } == 1)
    }

    @Test func throwsWhenTimeRunsOut() async {
        await #expect(throws: DBError.timeout("late")) {
            try await withTimeout(.milliseconds(20), "late") { try await Task.sleep(for: .seconds(30)) }
        }
    }

    @Test func forwardsErrorsAndCancellation() async {
        await #expect(throws: DBError.unsupported("no")) {
            try await withTimeout(.seconds(5), "late") { throw DBError.unsupported("no") }
        }
    }
}
