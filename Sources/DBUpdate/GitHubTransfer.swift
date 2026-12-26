import DBCore
import Foundation
import Synchronization

/// Where the list and the disk images come from. Tests have others.
public protocol ReleaseSource: Sendable {
    func list() async throws -> Data
    /// Writes the disk image in a new file.
    /// - Parameter progress: from 0 to 1.
    func download(_ release: Release, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws
}

extension ReleaseSource {
    /// `nil` when `current` is the newest one that can be installed.
    public func newest(after current: ReleaseVersion) async throws -> Release? { try ReleaseList.newest(in: await list(), after: current) }
}

/// GitHub, without an account. The requests say nothing about the user, not even the version that they have (UPD-8).
public struct GitHub: ReleaseSource {
    private let configuration: @Sendable () -> URLSessionConfiguration

    public init() { self.init { .ephemeral } }

    init(configuration: @escaping @Sendable () -> URLSessionConfiguration) { self.configuration = configuration }

    public func list() async throws -> Data {
        // With its notes, a release has a few KB.
        let request = URLRequest(url: Release.list, timeoutInterval: 30), list = Mutex(Data())
        try await GitHubTransfer.run(request, accepting: "application/vnd.github+json", limit: 8 << 20, deadline: 60, configuration()) { part in list.withLock { $0.append(part) } }
        return list.withLock { $0 }
    }

    public func download(_ release: Release, to file: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let descriptor = open(file.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw UpdateError.file(String(cString: strerror(errno))) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), received = Mutex(0)
        try await GitHubTransfer.run(URLRequest(url: release.image, timeoutInterval: 60), accepting: "application/octet-stream", limit: release.size, deadline: 3600, configuration()) { part in
            try output.write(contentsOf: part)
            let total = received.withLock { total in
                total += part.count
                return total
            }
            progress(Double(total) / Double(release.size))
        }
        try output.close()
    }
}

/// One `GET` whose answer goes to `sink` as it arrives. It only talks to GitHub, also after a redirect, and only over HTTPS.
final class GitHubTransfer: NSObject, URLSessionDataDelegate {
    private struct State {
        var received = 0
        /// Why it stopped, when this side decided it.
        var reason: UpdateError?
        var continuation: CheckedContinuation<Void, any Error>?
    }

    /// The files of the releases are in the third one. They were in the last one until 2025.
    private static let hosts: Set = ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]

    static func allows(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host(percentEncoded: false)?.lowercased() else { return false }
        return hosts.contains(host) && url.port ?? 443 == 443 && url.user == nil && url.password == nil
    }

    private let limit: Int
    private let sink: @Sendable (Data) throws -> Void
    private let state = Mutex(State())

    private init(limit: Int, sink: @escaping @Sendable (Data) throws -> Void) { (self.limit, self.sink) = (limit, sink) }

    /// - Parameters:
    ///   - limit: Bytes of the answer, after decompression.
    ///   - deadline: Seconds for the whole answer.
    static func run(_ request: URLRequest, accepting type: String, limit: Int, deadline: TimeInterval, _ configuration: URLSessionConfiguration,
                    sink: @escaping @Sendable (Data) throws -> Void) async throws {
        guard allows(request.url) else { throw UpdateError.strangeAddress }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.timeoutIntervalForResource = deadline
        // GitHub needs a name. By default macOS sends the versions of the app and of the system, and the languages of the user.
        configuration.httpAdditionalHeaders = ["User-Agent": "Maki", "Accept-Language": "en", "Accept": type]
        let transfer = GitHubTransfer(limit: limit, sink: sink)
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.state.withLock { $0.continuation = continuation }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private func stop(_ task: URLSessionTask, because reason: UpdateError) {
        state.withLock { if $0.reason == nil { $0.reason = reason } }
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard Self.allows(request.url) else {
            completionHandler(nil)
            return stop(task, because: .strangeAddress)
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let problem: UpdateError? = switch status {
        case 200: !Self.allows(response.url) ? .strangeAddress : response.expectedContentLength > Int64(limit) ? .tooLong : nil
        case 403, 429: .tooManyRequests
        default: .unexpectedAnswer(status: status)
        }
        completionHandler(problem == nil ? .allow : .cancel)
        if let problem { stop(dataTask, because: problem) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let isTooLong = state.withLock { state -> Bool? in
            guard state.reason == nil else { return nil }
            state.received += data.count
            return state.received > limit
        }
        guard let isTooLong else { return }
        if isTooLong { return stop(dataTask, because: .tooLong) }
        do { try sink(data) } catch { stop(dataTask, because: .wrap(error)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, reason) = state.withLock { state in
            defer { state.continuation = nil }
            return (state.continuation, state.reason)
        }
        switch (reason, error) {
        case (let reason?, _): continuation?.resume(throwing: reason)
        case (nil, nil): continuation?.resume()
        case (nil, let error?):
            // The text of macOS can have the whole address, so it is not used.
            let problem: any Error = switch (error as? URLError)?.code {
            case .cancelled?: CancellationError()
            case .notConnectedToInternet?, .dataNotAllowed?, .internationalRoamingOff?: UpdateError.offline
            default: UpdateError.connectionFailed
            }
            continuation?.resume(throwing: problem)
        }
    }

    /// GitHub asks for no certificate and no password. macOS would look for them in the Keychain of the user.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let isExpected = space.authenticationMethod == NSURLAuthenticationMethodServerTrust || space.isProxy()
        completionHandler(isExpected ? .performDefaultHandling : .rejectProtectionSpace, nil)
    }
}
