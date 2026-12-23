import DBCore
import Foundation

/// One request to a service that speaks HTTPS. It is redacted because its headers and its body can have a token.
public struct HTTPRequest: Sendable, Redacted {
    public enum Method: String, Sendable { case get = "GET", post = "POST", put = "PUT", delete = "DELETE" }

    public var method: Method
    public var url: URL
    /// Without `Authorization`, which goes in `bearerToken`.
    public var headers: [String: String]
    public var bearerToken: String?
    public var body: Data?
    /// For the whole exchange.
    public var timeout: Duration
    /// Bytes of the answer. A longer one is an error, and never arrives whole to the memory.
    public var responseLimit: Int

    public init(_ method: Method = .get, _ url: URL, headers: [String: String] = [:], bearerToken: String? = nil, body: Data? = nil,
                timeout: Duration = .seconds(30), responseLimit: Int = 64 << 20) {
        self.method = method
        self.url = url
        self.headers = headers
        self.bearerToken = bearerToken
        self.body = body
        self.timeout = timeout
        self.responseLimit = responseLimit
    }

    public var description: String { "\(method.rawValue) request" }
}

public struct HTTPResponse: Sendable {
    /// Any one, also 4xx and 5xx: only the service knows what they mean.
    public var status: Int
    /// Names in lowercase.
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// What the drivers of HTTP services need from the network. Tests give answers of their own.
///
/// An implementation keeps nothing between requests: no cache, no cookies, no stored credentials. It follows no redirect, refuses a token for
/// a URL that is not `https` unless the host is this Mac, and never retries by itself. Cancelling the task stops the request.
public protocol HTTPExchanging: Sendable {
    /// - Throws: `DBError`. `.outcomeUnknown` if the request may have arrived but its answer did not, whatever the reason: only the caller knows
    ///   if that matters, and its message also works without it. A `get` changes nothing, so it says the reason instead. `.cancelled` says
    ///   nothing about what the service did.
    ///
    /// macOS does not notice when an answer in chunks (HTTP/1.1) is cut between two of them. Check that its JSON is complete, or its last line.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// The answer to a request whose body arrives in lines, as the cursors of Hrana do.
public struct HTTPLineResponse: Sendable {
    /// Any one. When it is not the expected one, `text(upTo:)` reads what the service says about it.
    public var status: Int
    /// Names in lowercase.
    public var headers: [String: String]
    /// Lines without their line end; the last one may not have it. Only one task can read them. Dropping them, or cancelling the task that
    /// reads, stops the request.
    public var lines: AsyncThrowingStream<Data, any Error>

    public init(status: Int, headers: [String: String] = [:], lines: AsyncThrowingStream<Data, any Error>) {
        self.status = status
        self.headers = headers
        self.lines = lines
    }

    /// The lines that are left, for the body of an error. What passes `limit` is cut and stops the request.
    public func text(upTo limit: Int = 64 << 10) async throws -> Data {
        var result = Data()
        for try await line in lines {
            if !result.isEmpty { result.append(0x0A) }
            result.append(line.prefix(max(0, limit - result.count)))
            if result.count >= limit { break }
        }
        return result
    }
}

/// For answers that are read as they arrive, instead of whole.
public protocol HTTPStreaming: HTTPExchanging {
    /// Returns when the answer starts. The server is only read as fast as the lines are taken. macOS keeps the first 512 bytes until there are
    /// more, unless the type of the answer is clear, as `application/json` is.
    ///
    /// Here `timeout` limits each wait, for the start of the answer and for more of it, and not the whole exchange. `responseLimit` is still
    /// for all of it.
    /// - Parameter maximumLine: Bytes. A longer line is an error.
    /// - Throws: As `send` does, and so do the lines.
    func stream(_ request: HTTPRequest, maximumLine: Int) async throws -> HTTPLineResponse
}
