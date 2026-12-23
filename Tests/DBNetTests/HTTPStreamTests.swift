import DBCore
import DBNet
import Foundation
import Synchronization
import Testing

/// Answers in lines, as the cursors of Hrana.
@Suite(.timeLimit(.minutes(1))) struct HTTPStreamTests {
    let client = HTTPClient(hosts: HTTPHosts(["127.0.0.1"]))

    private func failure(_ operation: () async throws -> Any) async -> DBError? {
        do { _ = try await operation() } catch { return error as? DBError }
        return nil
    }

    private func lines(_ server: HTTPTestServer, _ path: String = "/", maximumLine: Int = 1 << 20) async throws -> [String] {
        let response = try await client.stream(HTTPRequest(.post, server.url(path), body: Data("x".utf8), timeout: .seconds(5)), maximumLine: maximumLine)
        var result: [String] = []
        for try await line in response.lines { result.append(String(decoding: line, as: UTF8.self)) }
        return result
    }

    @Test(arguments: [
        ("a\nb\nc\n", ["a", "b", "c"]), ("a\nb", ["a", "b"]), ("", []), ("\n\n", ["", ""]), ("a\r\nb\r\n", ["a", "b"]), ("a\rb\n", ["a\rb"]),
        ("ñ\u{2028}x\n", ["ñ\u{2028}x"]),
    ]) func cutsTheAnswerInLines(text: String, expected: [String]) async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/bytes") {
                try await peer.startChunks()
                for byte in text.utf8 { try await peer.chunk(Data([byte])) }
                try await peer.endChunks()
            } else {
                try await peer.answer(text)
            }
        }
        #expect(try await lines(server, "/bytes") == expected)
        #expect(try await lines(server) == expected)
    }

    @Test func givesEachLineWhenItArrives() async throws {
        let (steps, step) = AsyncStream.makeStream(of: Void.self)
        let server = try await HTTPTestServer { _, peer in
            try await peer.startChunks()
            try await peer.chunk("first\nsec")
            for await _ in steps { break }
            try await peer.chunk("ond\n")
            try await peer.endChunks()
        }
        let response = try await client.stream(HTTPRequest(.post, server.url()), maximumLine: 100)
        var iterator = response.lines.makeAsyncIterator()
        #expect(try await iterator.next() == Data("first".utf8))
        step.yield()
        #expect(try await iterator.next() == Data("second".utf8))
        #expect(try await iterator.next() == nil)
    }

    @Test func givesTheBodyOfAnError() async throws {
        let server = try await HTTPTestServer { request, peer in
            try await peer.answer(request.line.contains("/long") ? String(repeating: "x", count: 1 << 20) : "{\n\"error\":\"why\"}", status: "500 Error")
        }
        let response = try await client.stream(HTTPRequest(.post, server.url()), maximumLine: 1 << 20)
        #expect(response.status == 500)
        #expect(try await response.text() == Data("{\n\"error\":\"why\"}".utf8))
        let long = try await client.stream(HTTPRequest(.post, server.url("/long")), maximumLine: 2 << 20)
        #expect(try await long.text(upTo: 100).count == 100)
    }

    @Test func boundsLinesAndTheWholeAnswer() async throws {
        let server = try await HTTPTestServer { request, peer in
            try await peer.startChunks()
            let part = Data(String(repeating: request.line.contains("/lines") ? "short\n" : "x", count: 10_000).utf8)
            for _ in 0..<10_000 { try await peer.chunk(part) }
        }
        #expect(await failure { try await lines(server, maximumLine: 50_000) } == .outcomeUnknown("“127.0.0.1” sent a line that is too long."))
        let request = HTTPRequest(.post, server.url("/lines"), responseLimit: 1 << 20)
        var count = 0
        let error = await failure {
            for try await _ in try await client.stream(request, maximumLine: 100).lines { count += 1 }
            return count
        }
        #expect(error == .outcomeUnknown("“127.0.0.1” answered with more than 1 MB, which is the limit."))
        // What arrived before is still there.
        #expect(count > 100_000)
    }

    /// A result of any size must not end in memory because the grid takes its first rows only.
    @Test func theServerWaitsForTheReader() async throws {
        let sent = Mutex(0), total = 150
        let line = Data(repeating: 0x61, count: 1 << 20) + Data([0x0A])
        let server = try await HTTPTestServer { _, peer in
            try await peer.startChunks()
            for _ in 0..<total {
                try await peer.chunk(line)
                sent.withLock { $0 += 1 }
            }
            try await peer.endChunks()
        }
        let response = try await client.stream(HTTPRequest(.post, server.url(), responseLimit: .max), maximumLine: 2 << 20)
        var iterator = response.lines.makeAsyncIterator()
        _ = try await iterator.next()
        try await Task.sleep(for: .milliseconds(500))
        #expect(sent.withLock { $0 } < 60, "\(sent.withLock { $0 }) MB")
        var received = 1
        while let next = try await iterator.next() { received += next.count == 1 << 20 ? 1 : 0 }
        #expect(received == total)
    }

    @Test func eachWaitHasALimitAndNotTheWhole() async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/never") { return }
            try await peer.startChunks()
            for number in 0..<6 {
                try await peer.chunk("\(number)\n")
                try await Task.sleep(for: .milliseconds(150))
            }
            if request.line.contains("/stops") { return }
            try await peer.endChunks()
        }
        let request = { (path: String) in HTTPRequest(.post, server.url(path), timeout: .milliseconds(600)) }
        #expect(await failure { try await client.stream(request("/never"), maximumLine: 100) } == .outcomeUnknown("“127.0.0.1” did not answer in time."))
        let whole = try await client.stream(request("/slow"), maximumLine: 100)
        var count = 0
        for try await _ in whole.lines { count += 1 }
        #expect(count == 6)
        let stopped = try await client.stream(request("/stops"), maximumLine: 100)
        #expect(await failure { for try await _ in stopped.lines { count += 1 }; return count } == .outcomeUnknown("“127.0.0.1” did not answer in time."))
        #expect(count == 12)
    }

    @Test(arguments: [true, false]) func leavingStopsTheServer(isCancelled: Bool) async throws {
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let server = try await HTTPTestServer { _, peer in
            defer { end.yield() }
            try await peer.startChunks()
            while true { try await peer.chunk(String(repeating: "x", count: 65_535) + "\n") }
        }
        // The client can go before its answers.
        let request = HTTPRequest(.post, server.url(), responseLimit: .max)
        let task = Task {
            let response = try await HTTPClient(hosts: HTTPHosts(["127.0.0.1"])).stream(request, maximumLine: 1 << 20)
            var count = 0
            for try await _ in response.lines {
                count += 1
                if count == 200, !isCancelled { break }
            }
            return count
        }
        if isCancelled {
            while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(50))
            task.cancel()
            _ = try? await task.value
        } else {
            #expect(try await task.value == 200)
        }
        // Writing fails once the connection is closed.
        for await _ in ends { break }
    }
}
