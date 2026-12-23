import DBCore
import Foundation
import Security
import Synchronization

/// One request in progress. The answer waits here until somebody takes it.
final class HTTPTransfer: NSObject, URLSessionDataDelegate {
    struct Head: Sendable { let status: Int; let headers: [String: String] }

    /// What the certificates of both sides are checked and made with.
    struct TLS: Sendable {
        /// `nil` for the authorities of macOS.
        var authority: String?
        var identity: ClientCertificate?

        static func load(_ config: TLSConfig) async throws -> TLS {
            var tls = TLS()
            let path = config.caCertificatePath
            tls.authority = path?.isEmpty == false && path != CertificateVerifier.systemAuthorities ? path : nil
            if tls.authority != nil { _ = try tls.verifier(for: "localhost") }
            if let identity = config.clientIdentity { tls.identity = try await ClientCertificate.load(identity) }
            return tls
        }

        func verifier(for host: String) throws(DBError) -> CertificateVerifier {
            try CertificateVerifier(TLSConfig(mode: .verifyFull, caCertificatePath: authority), serverName: host)
        }
    }

    private struct State {
        var head: Head?
        var parts: [Data] = []
        var waiting = 0
        var received = 0
        var isPaused = false
        var isCancelled = false
        var signal: OneShot<Void>?
        /// Why it stopped, when this side decided it.
        var reason: DBError?
        /// `nil` inside when it ended well.
        var end: DBError??
        var wasSent = true
        var needsIdentity = false
        var onEnd: [CheckedContinuation<Void, Never>] = []
    }

    /// A day. See `HTTPClient.configuration`.
    static let systemTimeout: TimeInterval = 86400
    /// Bytes that wait here before a server is not read anymore.
    private static let patience = 4 << 20

    let host: String
    private let task: URLSessionDataTask
    private let tls: TLS
    private let isRead: Bool
    private let responseLimit: Int
    /// For answers of any size. The queue of the session is then only for this request.
    private let waitsForReader: Bool
    /// Suspending the task is the documented way, but macOS forgets it at times when it goes on and stops again soon.
    private let reading = DispatchSemaphore(value: 0)
    private let onCompletion: @Sendable () -> Void
    private let state = Mutex(State())

    init(_ task: URLSessionDataTask, host: String, tls: TLS, isRead: Bool, responseLimit: Int, waitsForReader: Bool,
         onCompletion: @escaping @Sendable () -> Void = {}) {
        self.task = task
        self.host = host
        self.tls = tls
        self.isRead = isRead
        self.responseLimit = responseLimit
        self.waitsForReader = waitsForReader
        self.onCompletion = onCompletion
        super.init()
        task.delegate = self
        task.resume()
    }

    var silence: String { "“\(host)” did not answer in time." }

    func cancel() {
        state.withLock { state in
            state.isCancelled = true
            continueReading(&state)
        }
        task.cancel()
    }

    private func continueReading(_ state: inout State) {
        guard state.isPaused else { return }
        state.isPaused = false
        reading.signal()
    }

    // MARK: Taking the answer

    func head() async throws -> Head {
        try await wait { state throws(DBError) in
            if let head = state.head { return head }
            if let end = state.end { throw end ?? .connection("“\(self.host)” closed the connection without an answer.") }
            return nil
        }
    }

    /// `nil` at the end. An error comes after everything that arrived before it.
    func next() async throws -> Data? {
        try await wait { state throws(DBError) -> Data?? in
            guard !state.parts.isEmpty else {
                guard let end = state.end else { return nil }
                if let end { throw end }
                return .some(nil)
            }
            // HTTP/2 gives many small ones.
            var part = state.parts[0]
            for other in state.parts.dropFirst() { part.append(other) }
            state.parts = []
            state.waiting = 0
            self.continueReading(&state)
            return part
        }
    }

    /// Until `take` gives something. Only one task can wait.
    private func wait<Value: Sendable>(_ take: (inout State) throws(DBError) -> Value?) async throws -> Value {
        while true {
            guard !Task.isCancelled else { throw DBError.cancelled }
            let signal = OneShot<Void>()
            let value = try state.withLock { state throws(DBError) -> Value? in
                let value = try take(&state)
                if value == nil { state.signal = signal }
                return value
            }
            if let value { return value }
            try await signal.value()
        }
    }

    /// Stops the request and gives its error, which depends on whether it had left this Mac. Call it once, with what a wait threw.
    func explain(_ error: any Error) async -> DBError {
        let error = error as? DBError ?? .cancelled
        cancel()
        // macOS says at the end if it sent the request.
        await withCheckedContinuation { continuation in
            let isOver = state.withLock { state in
                if state.end != nil { return true }
                state.onEnd.append(continuation)
                return false
            }
            if isOver { continuation.resume() }
        }
        guard case .timeout(let message) = error else { return error }
        return state.withLock { !isRead && $0.wasSent } ? .outcomeUnknown(message) : error
    }

    // MARK: Following the request

    private func stop(because reason: DBError) {
        state.withLock { if $0.reason == nil { $0.reason = reason } }
        cancel()
    }

    /// The error of an answer that did not arrive whole.
    func lost(_ message: String) -> DBError { isRead ? .connection(message) : .outcomeUnknown(message) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
        stop(because: .connection("“\(host)” sent the request to another address, which is not allowed."))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        let signal = state.withLock { state in
            // A redirect that was refused also gets here.
            if state.reason == nil { state.head = Head(status: response.statusCode, headers: headers) }
            return state.signal.take()
        }
        signal?.resolve(.success(()))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (signal, isTooLong, isPaused) = state.withLock { state -> (OneShot<Void>?, Bool, Bool) in
            guard state.reason == nil, !state.isCancelled else { return (nil, false, false) }
            // After decompression, so a small answer cannot become an enormous one.
            let isTooLong = data.count > responseLimit - state.received
            let data = isTooLong ? data.prefix(max(0, responseLimit - state.received)) : data
            state.received += data.count
            state.waiting += data.count
            if !data.isEmpty { state.parts.append(data) }
            guard !isTooLong else { return (nil, true, false) }
            state.isPaused = waitsForReader && state.waiting >= Self.patience
            return (state.signal.take(), false, state.isPaused)
        }
        if isTooLong { stop(because: lost("“\(host)” answered with more than \(responseLimit.formatted(.byteCount(style: .memory))), which is the limit.")) }
        signal?.resolve(.success(()))
        // Nothing else arrives while this waits, and then the server cannot send more.
        if isPaused { reading.wait() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // Without them, the request may have left.
        guard !metrics.transactionMetrics.isEmpty else { return }
        let wasSent = metrics.transactionMetrics.contains { $0.requestStartDate != nil }
        state.withLock { $0.wasSent = wasSent }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (signal, waiting) = state.withLock { state in
            state.end = .some(state.reason ?? error.map { describe($0, wasSent: state.wasSent, needsIdentity: state.needsIdentity && state.head == nil) })
            defer { state.onEnd = [] }
            return (state.signal.take(), state.onEnd)
        }
        signal?.resolve(.success(()))
        for continuation in waiting { continuation.resume() }
        onCompletion()
    }

    /// The text of macOS is not used, because it can have the whole address.
    private func describe(_ error: any Error, wasSent: Bool, needsIdentity: Bool) -> DBError {
        let code = (error as? URLError)?.code
        switch code {
        case .cancelled: return .cancelled
        case .cannotFindHost, .dnsLookupFailed: return .connection("The host “\(host)” does not exist, or it could not be resolved.")
        case .cannotConnectToHost: return .connection("Nothing accepts connections at “\(host)”.")
        case .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed: return .connection("This Mac is not connected to the internet.")
        case .appTransportSecurityRequiresSecureConnection: return .tls("macOS does not let the app talk to “\(host)” without encryption.")
        case .clientCertificateRequired: return .tls("“\(host)” asks for a client certificate.")
        case .clientCertificateRejected: return .tls("“\(host)” rejected the client certificate.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot:
            return .tls("The encrypted connection with “\(host)” failed.")
        case .timedOut where !wasSent: return .timeout(silence)
        case .timedOut: return lost(silence)
        // The server says why with TLS 1.3 too, but macOS keeps it.
        case _ where wasSent && needsIdentity: return lost("“\(host)” closed the connection. It asks for a client certificate, and there is none.")
        case _ where wasSent: return lost("The connection with “\(host)” was lost before the end of its answer.")
        default: return .connection("Could not connect to “\(host)”.")
        }
    }

    // MARK: Certificates

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            if let problem = problem(with: trust, host: space.host) {
                stop(because: problem)
                completionHandler(.cancelAuthenticationChallenge, nil)
            } else if tls.authority == nil {
                // With the authorities of macOS, its own check still has to pass.
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.useCredential, URLCredential(trust: trust))
            }
        case NSURLAuthenticationMethodClientCertificate:
            // Without a credential macOS would look for one in the keychain of the user.
            if tls.identity == nil { state.withLock { $0.needsIdentity = true } }
            completionHandler(.useCredential, space.isProxy() ? nil : tls.identity?.credential)
        case _ where space.isProxy():
            completionHandler(.performDefaultHandling, nil)
        default:
            // Passwords and Kerberos: the answer that asks for them is the result. macOS asks once more before it gives it, whatever this says,
            // which does no harm because the server refused the first one.
            completionHandler(.rejectProtectionSpace, nil)
        }
    }

    private func problem(with trust: SecTrust, host: String) -> DBError? {
        do throws(DBError) { return try tls.verifier(for: host).problem(with: trust) } catch { return error }
    }
}

/// Cuts the answer in lines.
actor HTTPLineReader {
    private let transfer: HTTPTransfer
    private let owner: HTTPClient
    private let maximumLine: Int
    private let silenceLimit: Duration
    private var buffer = Data()
    /// Where the first line that was not taken starts, and until where there is no line end.
    private var start = 0, scanned = 0
    private var isOver = false

    init(_ transfer: HTTPTransfer, owner: HTTPClient, maximumLine: Int, silenceLimit: Duration) {
        self.transfer = transfer
        self.owner = owner
        self.maximumLine = maximumLine
        self.silenceLimit = silenceLimit
    }

    deinit { transfer.cancel() }

    func next() async throws -> Data? {
        while !isOver {
            if let end = lineEnd() {
                guard end - start <= maximumLine else { throw await tooLong() }
                let line = buffer.subdata(in: start..<(end > start && buffer[end - 1] == 0x0D ? end - 1 : end))
                (start, scanned) = (end + 1, end + 1)
                return line
            }
            guard buffer.count - start <= maximumLine else { throw await tooLong() }
            if start > 0 { buffer = buffer.subdata(in: start..<buffer.count) }
            (start, scanned) = (0, buffer.count)
            do {
                let transfer = transfer
                guard let part = try await withTimeout(silenceLimit, transfer.silence, operation: { try await transfer.next() }) else { break }
                buffer.append(part)
            } catch {
                isOver = true
                throw await transfer.explain(error)
            }
        }
        guard !isOver else { return nil }
        isOver = true
        return buffer.isEmpty ? nil : buffer
    }

    private func lineEnd() -> Int? {
        buffer.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard scanned < bytes.count, let base = bytes.baseAddress, let match = memchr(base + scanned, 0x0A, bytes.count - scanned) else { return nil }
            return UnsafeRawPointer(match) - base
        }
    }

    private func tooLong() async -> DBError {
        isOver = true
        return await transfer.explain(transfer.lost("“\(transfer.host)” sent a line that is too long."))
    }
}
