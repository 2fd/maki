import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBUpdate

/// The requests to GitHub (UPD-8). Nothing leaves this Mac: `FakeGitHub` answers inside of `URLSession`.
@Suite(.serialized, .timeLimit(.minutes(1)))
final class TransferTests {
    private let folder: TemporaryFolder
    private var github: GitHub { GitHub { let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [FakeGitHub.self]; return configuration } }

    init() throws {
        folder = try TemporaryFolder()
        FakeGitHub.reset()
    }

    private func download(_ release: Release) async throws -> Data {
        let file = folder.url.appending(path: "update.dmg")
        try await github.download(release, to: file) { _ in }
        return try Data(contentsOf: file)
    }

    @Test func sendsNothingAboutTheUser() async throws {
        FakeGitHub.answers["api.github.com"] = .init(body: Data("[]".utf8))
        #expect(try await github.list() == Data("[]".utf8))
        let request = try #require(FakeGitHub.requests.first), headers = request.allHTTPHeaderFields ?? [:]
        #expect(request.url == Release.list && request.httpMethod == "GET" && request.httpBody == nil)
        #expect(headers["User-Agent"] == "Maki" && headers["Accept-Language"] == "en")
        #expect(Set(headers.keys).isSubset(of: ["User-Agent", "Accept-Language", "Accept", "Accept-Encoding"]), "\(headers)")
        #expect(!headers.values.contains { $0.contains(AppIdentity.version) })
    }

    @Test func followsGitHubToItsFiles() async throws {
        let image = Data(repeating: 7, count: 300_000)
        FakeGitHub.answers["github.com"] = .init(redirect: "https://release-assets.githubusercontent.com/file?signature=x")
        FakeGitHub.answers["release-assets.githubusercontent.com"] = .init(body: image)
        #expect(try await download(Release(version: version("0.2.0"), size: image.count)) == image)
        #expect(FakeGitHub.requests.map { $0.url?.host() } == ["github.com", "release-assets.githubusercontent.com"])
    }

    @Test(arguments: ["https://evil.example/maki.dmg", "http://github.com/maki.dmg", "http://release-assets.githubusercontent.com/maki.dmg", "https://github.com.evil.example/x",
                      "https://evilgithub.com/x", "https://raw.githubusercontent.com/x", "https://user:password@github.com/x", "https://github.com:8443/x", "file:///etc/passwd"])
    func goesNowhereElse(address: String) async throws {
        FakeGitHub.answers["github.com"] = .init(redirect: address)
        await #expect(throws: UpdateError.strangeAddress) { try await self.download(Release(version: version("0.2.0"), size: 10)) }
        #expect(FakeGitHub.requests.count == 1)
        #expect(!GitHubTransfer.allows(URL(string: address)))
    }

    /// The first redirect is good and the second is not.
    @Test func looksAtEachRedirect() async throws {
        FakeGitHub.answers["github.com"] = .init(redirect: "https://objects.githubusercontent.com/x")
        FakeGitHub.answers["objects.githubusercontent.com"] = .init(redirect: "https://evil.example/x")
        await #expect(throws: UpdateError.strangeAddress) { try await self.download(Release(version: version("0.2.0"), size: 10)) }
        #expect(!FakeGitHub.requests.contains { $0.url?.host() == "evil.example" })
    }

    @Test(arguments: [true, false]) func stopsAnAnswerThatIsTooLong(saysItsLength: Bool) async throws {
        FakeGitHub.answers["github.com"] = .init(body: Data(repeating: 1, count: 200_000), saysItsLength: saysItsLength)
        await #expect(throws: UpdateError.tooLong) { try await self.download(Release(version: version("0.2.0"), size: 100_000)) }
        FakeGitHub.answers["api.github.com"] = .init(body: Data(repeating: 0x20, count: 9 << 20), saysItsLength: saysItsLength)
        await #expect(throws: UpdateError.tooLong) { try await self.github.list() }
        let written = try FileManager.default.attributesOfItem(atPath: folder.url.appending(path: "update.dmg").path)[.size] as? Int
        #expect(try #require(written) <= 100_000)
    }

    @Test func saysWhatGitHubAnswered() async throws {
        for (status, error) in [(404, UpdateError.unexpectedAnswer(status: 404)), (500, .unexpectedAnswer(status: 500)), (403, .tooManyRequests), (429, .tooManyRequests)] {
            FakeGitHub.answers["api.github.com"] = .init(status: status, body: Data("secret text".utf8))
            await #expect(throws: error) { try await self.github.list() }
        }
        FakeGitHub.answers = [:]
        await #expect(throws: UpdateError.offline) { try await self.github.list() }
    }

    /// The real one, with its redirect: MAKISQL_TEST_GITHUB=<https address of a file of a release, under 50 MB>.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MAKISQL_TEST_GITHUB"] != nil)) func theRealGitHub() async throws {
        let list = try await GitHub().list()
        _ = try ReleaseList.newest(in: list, after: version(AppIdentity.version))
        let address = try #require(URL(string: ProcessInfo.processInfo.environment["MAKISQL_TEST_GITHUB"] ?? "")), received = Mutex(0)
        try await GitHubTransfer.run(URLRequest(url: address), accepting: "application/octet-stream", limit: 50 << 20, deadline: 60, .ephemeral) { part in received.withLock { $0 += part.count } }
        #expect(received.withLock { $0 } > 0)
    }

    /// A link with that name could make it write somewhere else.
    @Test func writesOnlyANewFile() async throws {
        let victim = folder.url.appending(path: "victim")
        try Data("mine".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: folder.url.appending(path: "update.dmg"), withDestinationURL: victim)
        FakeGitHub.answers["github.com"] = .init(body: Data([1]))
        await #expect(throws: UpdateError.self) { try await self.download(Release(version: version("0.2.0"), size: 1)) }
        #expect(try Data(contentsOf: victim) == Data("mine".utf8))
    }
}

/// Answers instead of the network. `URLSession` creates it, so what it says is global.
final class FakeGitHub: URLProtocol, @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = Data()
        var saysItsLength = true
        var redirect: String?
    }

    private static let state = Mutex<(answers: [String: Answer], requests: [URLRequest])>(([:], []))
    static var answers: [String: Answer] { get { state.withLock { $0.answers } } set { state.withLock { $0.answers = newValue } } }
    static var requests: [URLRequest] { state.withLock { $0.requests } }
    static func reset() { state.withLock { $0 = ([:], []) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.state.withLock { $0.requests.append(request) }
        guard let url = request.url, let answer = Self.answers[url.host() ?? ""] else { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        if let redirect = answer.redirect, let next = URL(string: redirect), let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirect]) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: answer.saysItsLength ? ["Content-Length": "\(answer.body.count)"] : [:]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: answer.body.count, by: 65_536) { client?.urlProtocol(self, didLoad: answer.body.dropFirst(start).prefix(65_536)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
