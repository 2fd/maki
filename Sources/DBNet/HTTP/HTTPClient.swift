import DBCore
import Foundation
import Synchronization

/// The only hosts that a client talks to. A credential must not leave for another one because of an address that a file or a server gave.
public struct HTTPHosts: Sendable, Hashable {
    private let names: Set<String>
    private let domains: Set<String>

    /// - Parameter domains: Every name under them is allowed, but not the domain itself.
    public init(_ names: [String], subdomainsOf domains: [String] = []) {
        self.names = Set(names.map(Self.normalized))
        self.domains = Set(domains.map(Self.normalized))
    }

    public func contains(_ host: String) -> Bool {
        let host = Self.normalized(host)
        guard !host.isEmpty else { return false }
        return names.contains(host) || domains.contains { !$0.isEmpty && host.hasSuffix("." + $0) && host.count > $0.count + 1 }
    }

    private static func normalized(_ host: String) -> String {
        let host = host.lowercased()
        return host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }
}

/// Talks to services over HTTPS, with the promises of `HTTPExchanging`.
///
/// The certificate of the server and its name are always checked. Plain `http` is only for this Mac, with or without a token.
///
/// macOS itself may repeat a `get` whose connection was lost, never a `post`: use `post` for whatever changes something.
public final class HTTPClient: HTTPStreaming {
    private let hosts: HTTPHosts
    private let tls: HTTPTransfer.TLS
    private let remote = HTTPSessions(usesProxies: true)
    /// A proxy must not see what goes to this Mac in plain text.
    private let local = HTTPSessions(usesProxies: false)

    public convenience init(hosts: HTTPHosts) { self.init(hosts, HTTPTransfer.TLS()) }

    /// For servers with a CA of their own, or that ask for a client certificate.
    /// - Parameter tls: Only those two count. Whatever its mode is, everything is checked.
    /// - Throws: `DBError.tls` when one of the two cannot be used.
    public convenience init(hosts: HTTPHosts, tls: TLSConfig) async throws {
        self.init(hosts, try await HTTPTransfer.TLS.load(tls))
    }

    private init(_ hosts: HTTPHosts, _ tls: HTTPTransfer.TLS) {
        self.hosts = hosts
        self.tls = tls
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let transfer = try start(request)
        do {
            return try await withTimeout(request.timeout, transfer.silence) {
                let head = try await transfer.head()
                var body = Data()
                while let part = try await transfer.next() { body.append(part) }
                return HTTPResponse(status: head.status, headers: head.headers, body: body)
            }
        } catch {
            throw await transfer.explain(error)
        }
    }

    public func stream(_ request: HTTPRequest, maximumLine: Int) async throws -> HTTPLineResponse {
        let transfer = try start(request, isStream: true)
        do {
            let head = try await withTimeout(request.timeout, transfer.silence) { try await transfer.head() }
            // It keeps this client, whose end would stop the request.
            let reader = HTTPLineReader(transfer, owner: self, maximumLine: maximumLine, silenceLimit: request.timeout)
            return HTTPLineResponse(status: head.status, headers: head.headers, lines: AsyncThrowingStream { try await reader.next() })
        } catch {
            throw await transfer.explain(error)
        }
    }

    private func start(_ request: HTTPRequest, isStream: Bool = false) throws(DBError) -> HTTPTransfer {
        guard let host = request.url.host(percentEncoded: false), !host.isEmpty, request.url.user == nil, request.url.password == nil else {
            throw .connection("The address of the service is not valid.")
        }
        let name = ServerText.clean(host, limit: 100)
        guard hosts.contains(host) else { throw .connection("“\(name)” is not an address of this service. Nothing was sent.") }
        let isLocal = LocalHost.contains(host)
        switch request.url.scheme?.lowercased() {
        case "https": break
        case "http" where isLocal: break
        case "http": throw .tls("“\(name)” would get the request without encryption. Only https is allowed for other computers.")
        default: throw .connection("Only https addresses are allowed.")
        }
        var system = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: HTTPTransfer.systemTimeout)
        system.httpMethod = request.method.rawValue
        system.httpShouldHandleCookies = false
        system.httpBody = request.body
        var headers = request.headers
        if let token = request.bearerToken { headers["Authorization"] = "Bearer \(token)" }
        for (name, value) in headers {
            // A line break would start another header, and the message must not show the value.
            guard Self.isToken(name), value.utf8.allSatisfy({ (0x20...0x7E).contains($0) || $0 == 0x09 }) else {
                throw .connection(name == "Authorization" ? "The token has characters that no token can have. Check that it is complete and has no spaces."
                    : "A header of the request is not valid.")
            }
            system.setValue(value, forHTTPHeaderField: name)
        }
        let sessions = isLocal ? local : remote
        let session = isStream ? sessions.takeForStream() : sessions.shared
        return HTTPTransfer(session.dataTask(with: system), host: name, tls: tls, isRead: request.method == .get, responseLimit: request.responseLimit,
                            waitsForReader: isStream) { if isStream { sessions.giveBack(session) } }
    }

    private static func isToken(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x5F }
    }
}

/// Sessions that keep nothing. Their connections are used again.
private final class HTTPSessions: Sendable {
    let shared: URLSession
    private let configuration: URLSessionConfiguration
    /// An answer that waits for its reader stops its session, so each stream has one for itself while it lasts.
    private let idle = Mutex<[URLSession]>([])

    init(usesProxies: Bool) {
        configuration = .ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        // Its own limits would stop a long query: the ones of each request rule.
        configuration.timeoutIntervalForRequest = HTTPTransfer.systemTimeout
        // The language of the user is nobody's business, and errors are read in English.
        configuration.httpAdditionalHeaders = ["User-Agent": "\(AppIdentity.appName)/\(AppIdentity.version)", "Accept-Language": "en"]
        if !usesProxies { configuration.connectionProxyDictionary = [:] }
        shared = URLSession(configuration: configuration)
    }

    deinit {
        for session in idle.withLock({ $0 }) + [shared] { session.invalidateAndCancel() }
    }

    func takeForStream() -> URLSession { idle.withLock { $0.popLast() } ?? URLSession(configuration: configuration) }

    func giveBack(_ session: URLSession) { idle.withLock { $0.append(session) } }
}

/// This Mac by its unmistakable names. `HostPort.isLoopback` also takes some that a DNS server could send somewhere else.
enum LocalHost {
    static func contains(_ host: String) -> Bool {
        host.lowercased() == "localhost" || IPAddress(host)?.isLoopback == true
    }
}
