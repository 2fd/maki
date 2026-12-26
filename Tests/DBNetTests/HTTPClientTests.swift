import DBCore
@testable import DBNet
import Foundation
import Synchronization
import Testing

private let local = HTTPHosts(["127.0.0.1", "localhost"])

private func failure(_ operation: () async throws -> Any) async -> DBError? {
    do { _ = try await operation() } catch { return error as? DBError }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct HTTPClientTests {
    let client = HTTPClient(hosts: local)

    // MARK: Requests

    @Test func sendsWhatItIsAskedAndNothingMore() async throws {
        let server = try await HTTPTestServer { _, peer in try await peer.answer("done", status: "201 Created", headers: ["X-Kind": "Test"]) }
        let request = HTTPRequest(.post, server.url("/v1/query?a=1"), headers: ["Content-Type": "application/json"], bearerToken: "abc.def", body: Data("{}".utf8))
        let response = try await client.send(request)
        #expect(response.status == 201 && response.headers["x-kind"] == "Test" && response.body == Data("done".utf8))
        let received = try #require(server.requests.first)
        #expect(received.line == "POST /v1/query?a=1 HTTP/1.1")
        #expect(received.body == Data("{}".utf8))
        #expect(received.headers["authorization"] == "Bearer abc.def" && received.headers["content-type"] == "application/json")
        #expect(received.headers["accept-language"] == "en" && received.headers["cookie"] == nil)
        #expect(received.headers["user-agent"]?.hasPrefix("Maki") == true)
    }

    @Test(arguments: ["400 Bad Request", "401 Unauthorized", "403 Forbidden", "404 Not Found", "429 Too Many Requests", "500 Error", "503 Unavailable"])
    func givesEveryStatusToTheCaller(status: String) async throws {
        let server = try await HTTPTestServer { _, peer in
            try await peer.answer(#"{"error":"why"}"#, status: status, headers: ["WWW-Authenticate": "Bearer realm=\"x\""])
        }
        let response = try await client.send(HTTPRequest(.post, server.url(), bearerToken: "abc"))
        #expect(response.status == Int(status.prefix(3)) && response.body == Data(#"{"error":"why"}"#.utf8))
        #expect(server.requests.count == 1)
    }

    @Test func neverAnswersWithAPassword() async throws {
        for scheme in ["Basic realm=\"x\"", "Digest realm=\"x\", nonce=\"y\"", "Negotiate", "NTLM"] {
            let server = try await HTTPTestServer { _, peer in try await peer.answer("why", status: "401 Unauthorized", headers: ["WWW-Authenticate": scheme]) }
            let response = try await client.send(HTTPRequest(.post, server.url(), bearerToken: "abc"))
            #expect(response.status == 401 && response.body == Data("why".utf8))
            #expect(server.requests.allSatisfy { $0.headers["authorization"] == "Bearer abc" })
        }
    }

    @Test func keepsNoCookiesAndNoAnswers() async throws {
        let server = try await HTTPTestServer { _, peer in
            try await peer.answer("x", headers: ["Set-Cookie": "session=1; Path=/", "Cache-Control": "max-age=3600", "ETag": "\"1\""])
        }
        for _ in 0..<3 { _ = try await client.send(HTTPRequest(.get, server.url())) }
        #expect(server.requests.count == 3)
        #expect(server.requests.allSatisfy { $0.headers["cookie"] == nil && $0.headers["if-none-match"] == nil })
    }

    @Test func followsNoRedirect() async throws {
        let target = try await HTTPTestServer { _, peer in try await peer.answer("secret") }
        for status in ["301 Moved", "302 Found", "307 Temporary Redirect", "308 Permanent Redirect"] {
            let server = try await HTTPTestServer { _, peer in try await peer.answer("", status: status, headers: ["Location": target.url("/x").absoluteString]) }
            #expect(await failure { try await client.send(HTTPRequest(.post, server.url(), bearerToken: "abc")) }
                == .connection("“127.0.0.1” sent the request to another address, which is not allowed."))
        }
        #expect(target.connectionCount == 0)
    }

    // MARK: Where it goes

    @Test func onlyTalksToItsHosts() async throws {
        let server = try await HTTPTestServer { _, peer in try await peer.answer("x") }
        let client = HTTPClient(hosts: HTTPHosts(["api.example.com"], subdomainsOf: ["turso.io"]))
        #expect(await failure { try await client.send(HTTPRequest(.get, server.url(), bearerToken: "abc")) }
            == .connection("“127.0.0.1” is not an address of this service. Nothing was sent."))
        #expect(server.connectionCount == 0)
    }

    @Test(arguments: [
        ("api.example.com", true), ("API.Example.COM", true), ("shop-acme.turso.io", true), ("a.b.turso.io", true),
        ("turso.io", false), (".turso.io", false), ("evilturso.io", false), ("turso.io.example.com", false), ("x.api.example.com", false),
        ("api.example.com.", false), ("", false),
    ]) func matchesWholeNames(host: String, isAllowed: Bool) {
        #expect(HTTPHosts(["api.example.com"], subdomainsOf: ["turso.io", ""]).contains(host) == isAllowed)
    }

    @Test func plainHTTPIsOnlyForThisMac() async throws {
        let hosts = ["db.example.com", "192.168.1.10", "127.0.0.1.example.com", "0.0.0.0", "host.docker.internal", "x.localhost"]
        let client = HTTPClient(hosts: HTTPHosts(hosts))
        for host in hosts {
            for token in ["abc", nil] {
                let error = await failure { try await client.send(HTTPRequest(.get, #require(URL(string: "http://\(host):1/")), bearerToken: token)) }
                #expect(error == .tls("“\(host)” would get the request without encryption. Only https is allowed for other computers."))
            }
        }
    }

    @Test(arguments: [("127.0.0.1", true), ("127.1.2.3", true), ("LOCALHOST", true), ("::1", true), ("[::1]", true), ("128.0.0.1", false), ("::", false),
                      ("::ffff:10.0.0.1", false), ("", false)])
    func knowsThisMac(host: String, isLocal: Bool) { #expect(LocalHost.contains(host) == isLocal) }

    @Test(arguments: ["ftp://127.0.0.1/", "file:///etc/passwd", "data:text/plain,x", "https:///x", "https://user:secret@127.0.0.1/", "/relative"])
    func refusesOtherAddresses(address: String) async throws {
        let url = try #require(URL(string: address))
        guard case .connection(let message) = await failure({ try await client.send(HTTPRequest(.get, url)) }) else { return #expect(Bool(false)) }
        #expect(!message.contains("secret"))
    }

    /// A line break in a token would add headers of its own.
    @Test func refusesWhatIsNotAHeader() async throws {
        let server = try await HTTPTestServer { _, peer in try await peer.answer("x") }
        for request in [HTTPRequest(.get, server.url(), bearerToken: "secret\r\nX-Other: 1"), HTTPRequest(.get, server.url(), bearerToken: "secreto\u{F1}"),
                        HTTPRequest(.get, server.url(), headers: ["X-Key": "secret\n"]), HTTPRequest(.get, server.url(), headers: ["X Key:": "secret"])] {
            let error = await failure { try await client.send(request) }
            guard case .connection(let message) = error else { return #expect(Bool(false)) }
            #expect(!message.contains("secret"))
        }
        #expect(server.connectionCount == 0)
    }

    // MARK: Limits

    @Test func boundsTheAnswer() async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/exact") { return try await peer.answer(Data(count: 100_000)) }
            try await peer.startChunks()
            for _ in 0..<1000 { try await peer.chunk(Data(count: 100_000)) }
        }
        #expect(try await client.send(HTTPRequest(.get, server.url("/exact"), responseLimit: 100_000)).body.count == 100_000)
        let message = "“127.0.0.1” answered with more than 100 kB, which is the limit."
        for (method, expected) in [(HTTPRequest.Method.get, DBError.connection(message)), (.post, .outcomeUnknown(message))] {
            let error = await failure { try await client.send(HTTPRequest(method, server.url("/endless"), responseLimit: 102_400)) }
            #expect(error == expected)
        }
    }

    /// 50 MB of zeros in 50 kB.
    @Test func boundsWhatACompressedAnswerBecomes() async throws {
        let zeros = try (Data(count: 50 << 20) as NSData).compressed(using: .zlib) as Data
        let server = try await HTTPTestServer { _, peer in try await peer.answer(zeros, headers: ["Content-Encoding": "deflate"]) }
        #expect(zeros.count < 1 << 20)
        guard case .connection(let message) = await failure({ try await client.send(HTTPRequest(.get, server.url(), responseLimit: 1 << 20)) }) else {
            return #expect(Bool(false))
        }
        #expect(message.contains("more than 1 MB"))
    }

    // MARK: Failures

    @Test func aSilentServerRunsOutOfTime() async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/half") { try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhalf") }
        }
        let start = ContinuousClock.now
        for path in ["/", "/half"] {
            #expect(await failure { try await client.send(HTTPRequest(.get, server.url(path), timeout: .seconds(1))) }
                == .timeout("“127.0.0.1” did not answer in time."))
            // Whatever changes something may have done it.
            #expect(await failure { try await client.send(HTTPRequest(.post, server.url(path), body: Data("x".utf8), timeout: .seconds(1))) }
                == .outcomeUnknown("“127.0.0.1” did not answer in time."))
        }
        #expect(start.duration(to: .now) < .seconds(20))
    }

    @Test(arguments: [true, false]) func aLostConnectionIsNotRepeated(isAfterAnother: Bool) async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/first") { try await peer.answer("x") } else { peer.reset() }
        }
        if isAfterAnother { _ = try await client.send(HTTPRequest(.post, server.url("/first"))) }
        #expect(await failure { try await client.send(HTTPRequest(.post, server.url(), body: Data("x".utf8))) }
            == .outcomeUnknown("The connection with “127.0.0.1” was lost before the end of its answer."))
        #expect(server.requests.count { !$0.line.contains("/first") } == 1)
    }

    @Test func anAnswerThatIsCutIsNotAnAnswer() async throws {
        let server = try await HTTPTestServer { request, peer in
            if request.line.contains("/chunk") {
                try await peer.startChunks()
                try await peer.send("64\r\nhalf")
            } else {
                try await peer.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhalf")
            }
            peer.close()
        }
        for path in ["/chunk", "/length"] {
            #expect(await failure { try await client.send(HTTPRequest(.post, server.url(path))) } == .outcomeUnknown("The connection with “127.0.0.1” was lost before the end of its answer."), "\(path)")
        }
    }

    @Test func nothingListens() async throws {
        // Only root can take this port. The one of a server that is gone can be the one of another test.
        let url = try #require(URL(string: "http://127.0.0.1:1/"))
        #expect(await failure { try await client.send(HTTPRequest(.post, url, body: Data("x".utf8))) } == .connection("Nothing accepts connections at “127.0.0.1”."))
    }

    @Test func cancellingStopsTheRequest() async throws {
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let server = try await HTTPTestServer { _, _ in arrived.yield() }
        let request = HTTPRequest(.post, server.url(), body: Data("x".utf8))
        let task = Task { [client] in try await client.send(request) }
        for await _ in arrivals { break }
        task.cancel()
        #expect(await failure { try await task.value } == .cancelled)
        let late = Task { [client] in withUnsafeCurrentTask { $0?.cancel() }; return try await client.send(request) }
        #expect(await failure { try await late.value } == .cancelled)
    }

    @Test func errorsNeverHaveTheAddressNorTheToken() async throws {
        let server = try await HTTPTestServer { _, peer in peer.reset() }
        let request = HTTPRequest(.post, server.url("/path-secret?key=query-secret"), headers: ["X-Key": "header-secret"], bearerToken: "token-secret",
                                  body: Data("body-secret".utf8))
        let error = try #require(await failure { try await client.send(request) })
        #expect(!"\(error) \(error.localizedDescription)".contains("secret"))
    }

    @Test func manyAtTheSameTime() async throws {
        let server = try await HTTPTestServer { request, peer in try await peer.answer(request.body) }
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for number in 0..<50 {
                group.addTask { [client] in
                    let body = Data(repeating: UInt8(number), count: 10_000 + number)
                    return try await client.send(HTTPRequest(.post, server.url(), body: body)).body == body
                }
            }
            for try await isRight in group { #expect(isRight) }
        }
    }
}
