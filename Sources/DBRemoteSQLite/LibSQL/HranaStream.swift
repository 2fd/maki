import DBCore
import DBNet
import Foundation
import Synchronization

/// What went wrong with a request, and what is known about its statements.
struct HranaFailure: Error {
    enum Kind {
        /// The server said no, or it was not reached: nothing ran.
        case refused
        /// The stream is not there any more, nor its transaction. The statements of the request did not run.
        case lost
        /// There is no such page, or no such database.
        case missing
        /// The statements may have run.
        case doubtful
    }
    let kind: Kind
    let error: DBError
}

/// A server of libSQL, over HTTP.
final class HranaServer: Sendable {
    let address: HranaAddress
    private let http: any HTTPStreaming
    let token: String?
    /// For a database that is encrypted with a key of the user.
    private let encryptionKey: String?
    /// A value has 5 MB in the server that anybody can install, and base64 makes it a third longer.
    private static let longestLine = 64 << 20

    init(address: HranaAddress, token: String?, encryptionKey: String?, http: any HTTPStreaming) {
        (self.address, self.token, self.encryptionKey, self.http) = (address, token.flatMap { $0.isEmpty ? nil : $0 }, encryptionKey.flatMap { $0.isEmpty ? nil : $0 }, http)
    }

    private struct Body<Content: Encodable>: Encodable {
        let baton: String?
        let content: Content
        private enum CodingKeys: String, CodingKey { case baton }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            // Also when there is none.
            try container.encode(baton, forKey: .baton)
            try content.encode(to: encoder)
        }
    }
    private struct Pipeline: Encodable { let requests: [HranaRequest] }
    private struct Batch: Encodable { let batch: Steps; struct Steps: Encodable { let steps: [HranaStep] } }

    private func request(_ content: some Encodable, baton: String?, to url: URL, timeout: Duration, limit: Int) throws -> HTTPRequest {
        let encoder = JSONEncoder()
        // Some versions of the server do not read an escaped slash inside of a BLOB.
        encoder.outputFormatting = .withoutEscapingSlashes
        var headers = ["Content-Type": "application/json", "Accept": "application/json"]
        if let encryptionKey { headers["x-turso-encryption-key"] = encryptionKey }
        return HTTPRequest(.post, url, headers: headers, bearerToken: token, body: try encoder.encode(Body(baton: baton, content: content)), timeout: timeout, responseLimit: limit)
    }

    func pipeline(_ requests: [HranaRequest], baton: String?, at address: HranaAddress, path: String = "v3/pipeline", timeout: Duration) async throws -> HranaPipelineReply {
        if Task.isCancelled { throw HranaFailure(kind: .refused, error: .cancelled) }
        let request = try request(Pipeline(requests: requests), baton: baton, to: address.endpoint(path), timeout: timeout, limit: 128 << 20), response: HTTPResponse
        do { response = try await http.send(request) } catch { throw Self.failure(of: error) }
        guard response.status == 200 else { throw failure(status: response.status, body: response.body, hadBaton: baton != nil, headers: response.headers) }
        do {
            let reply = try HranaPipelineReply(response.body)
            guard reply.responses.count == requests.count else { throw JSONReader.Malformed() }
            return reply
        } catch { throw Self.unreadable }
    }

    func cursor(_ steps: [HranaStep], baton: String?, at address: HranaAddress, timeout: Duration) async throws -> AsyncThrowingStream<Data, any Error> {
        if Task.isCancelled { throw HranaFailure(kind: .refused, error: .cancelled) }
        let request = try request(Batch(batch: .init(steps: steps)), baton: baton, to: address.endpoint("v3/cursor"), timeout: timeout, limit: .max)
        do {
            let response = try await http.stream(request, maximumLine: Self.longestLine)
            guard response.status == 200 else { throw failure(status: response.status, body: try await response.text(), hadBaton: baton != nil, headers: response.headers) }
            return response.lines
        } catch let error as HranaFailure { throw error } catch { throw Self.failure(of: error) }
    }

    /// `sqld 0.24.33 (…)`. It needs no token, so it gets none.
    func version(timeout: Duration) async throws -> String? {
        let response = try await http.send(HTTPRequest(.get, address.endpoint("version"), timeout: timeout, responseLimit: 4096))
        return response.status == 200 ? String(decoding: response.body, as: UTF8.self).printable(limit: 100) : nil
    }

    // MARK: Failures

    static let unreadable = HranaFailure(kind: .doubtful, error: .protocolViolation("The server sent an answer that is not complete, or that this app cannot read."))

    /// Of the network. Everything here is a `POST`, whatever its statements do.
    static func failure(of error: any Error) -> HranaFailure {
        switch error.asDBError {
        case .outcomeUnknown(let message): HranaFailure(kind: .doubtful, error: .connection(message))
        case .cancelled: HranaFailure(kind: .doubtful, error: .cancelled)
        case let other: HranaFailure(kind: .refused, error: other)
        }
    }

    /// The body is `{"error": "…"}`, `{"message": "…", "code": "…"}` or plain text.
    private func failure(status: Int, body: Data, hadBaton: Bool, headers: [String: String]) -> HranaFailure {
        var answer = HranaError(message: String(decoding: body.prefix(4096), as: UTF8.self))
        var reader = JSONReader(body), nested: HranaError?
        if (try? reader.kind()) == .object {
            var plain = HranaError()
            let isRead = (try? reader.object { reader, key in
                switch key {
                case "error": nested = try HranaError(&reader)
                case "message": plain.message = try reader.optionalString() ?? ""
                case "code": plain.code = try reader.optionalString()
                default: try reader.skip()
                }
            }) != nil
            if isRead { answer = nested ?? plain }
        }
        let message = answer.message.hiding([token, encryptionKey]).printable(limit: 2000)
        func refused(_ error: DBError) -> HranaFailure { HranaFailure(kind: .refused, error: error) }
        func server(_ text: String) -> DBError { .server(ServerError(message: message.isEmpty ? text : "\(text) \(message)", code: answer.code ?? String(status))) }

        switch status {
        case 401: return refused(.authentication("The server did not accept the token. It may be wrong, expired, or for another database. \(message)".trimmingCharacters(in: .whitespaces)))
        case 403: return refused(server(Self.forbidden))
        case 400, 404:
            if hadBaton, status == 404 || answer.code == "STREAM_EXPIRED" || message.localizedCaseInsensitiveContains("expired") || message.localizedCaseInsensitiveContains("baton") {
                return HranaFailure(kind: .lost, error: .connection("The server ended the transaction, which was idle or took too long. Nothing of it was saved."))
            }
            if status == 404 { return HranaFailure(kind: .missing, error: .connection("There is no database at “\(address.hostName)”. \(message)".trimmingCharacters(in: .whitespaces))) }
            if let token, token.split(separator: ".").count != 3 { return refused(.authentication("The server did not accept the request, and the token does not look like one of Turso. \(message)".trimmingCharacters(in: .whitespaces))) }
            return refused(server("The server did not accept the request."))
        case 429: return refused(server("The server has too many requests now. Try again in a moment."))
        case 503: return refused(server("The server cannot take more work now. Try again in a moment."))
        case 200..<400, 408, 500...:
            // This is how a cursor says that it cannot read a statement.
            if message.contains("could not be parsed") || message.localizedCaseInsensitiveContains("unsupported statement") {
                return refused(.server(ServerError(message: message.replacing("Internal Error: ", with: "").replacing("`", with: ""), code: "SQL_PARSE_ERROR")))
            }
            return HranaFailure(kind: .doubtful, error: server("The server failed (status \(status))."))
        default: return refused(server("The server did not accept the request (status \(status))."))
        }
    }

    /// Of a statement.
    func error(_ error: HranaError) -> DBError {
        let message = error.message.hiding([token, encryptionKey]).printable(limit: 2000)
        var failure = ServerError(message: message.replacing(/^(?:SQLite error|SQL input error|SQLite input error):\s/, with: ""), code: error.code?.printable(limit: 60))
        switch error.code {
        case "BLOCKED": failure.hint = "Turso does this when the plan has no more reads, writes or space for the month. Look at the usage of the account."
        case "SQLITE_READONLY", "SQLITE_AUTH": failure.hint = "The token may only allow reading."
        default: break
        }
        return .server(failure)
    }
}

/// One stream: what goes through it shares a connection with the database, and so a transaction. Only one request at a time, and each answer
/// has the baton for the next one. For one task.
final class HranaStream: Sendable {
    let server: HranaServer
    private struct State {
        var baton: String?
        var address: HranaAddress
        var wasUsed = false
    }
    private let state: Mutex<State>

    init(_ server: HranaServer) {
        self.server = server
        state = Mutex(State(address: server.address))
    }

    /// The server still has it.
    var isOpen: Bool { state.withLock { $0.baton != nil } }

    /// The baton is good only once, whatever the answer is.
    private func takeBaton() throws -> (String?, HranaAddress) {
        try state.withLock { state in
            guard state.baton != nil || !state.wasUsed else {
                throw HranaFailure(kind: .lost, error: .connection("The server ended the transaction. Nothing of it was saved."))
            }
            defer { (state.baton, state.wasUsed) = (nil, true) }
            return (state.baton, state.address)
        }
    }

    private func keep(_ baton: String?, _ baseURL: String?) throws {
        do {
            try state.withLock { state in
                state.address = try state.address.following(baseURL)
                state.baton = baton
            }
        } catch { throw HranaFailure(kind: .doubtful, error: error.asDBError) }
    }

    func pipeline(_ requests: [HranaRequest], timeout: Duration) async throws -> [HranaResponse] {
        let (baton, address) = try takeBaton()
        let reply = try await server.pipeline(requests, baton: baton, at: address, timeout: timeout)
        try keep(reply.baton, reply.baseURL)
        return reply.responses
    }

    /// Dropping the cursor before its end stops what runs in the server.
    func cursor(_ steps: [HranaStep], timeout: Duration) async throws -> HranaCursor {
        let (baton, address) = try takeBaton()
        var cursor = HranaCursor(try await server.cursor(steps, baton: baton, at: address, timeout: timeout))
        guard case .start(let next, let baseURL)? = try await cursor.next() else { throw HranaServer.unreadable }
        try keep(next, baseURL)
        return cursor
    }

    /// Ends its transaction, if there is one. Whatever happens, the server does the same by itself some seconds later.
    func close() async { if isOpen { _ = try? await pipeline([.close], timeout: .seconds(5)) } }
}

struct HranaCursor {
    private var lines: AsyncThrowingStream<Data, any Error>.Iterator

    fileprivate init(_ lines: AsyncThrowingStream<Data, any Error>) { self.lines = lines.makeAsyncIterator() }

    /// `nil` at the end, which can also be a cut that macOS did not notice: the last step says if there was one.
    mutating func next(isolation: isolated (any Actor)? = #isolation) async throws -> HranaEntry? {
        while true {
            let line: Data?
            do { line = try await lines.next(isolation: isolation) } catch { throw HranaServer.failure(of: error) }
            guard let line else {
                // The stream also ends when the task is cancelled.
                if Task.isCancelled { throw HranaFailure(kind: .doubtful, error: .cancelled) }
                return nil
            }
            guard !line.isEmpty else { continue }
            do { return try HranaEntry(line) } catch { throw HranaServer.unreadable }
        }
    }
}

extension HranaServer: Redacted {
    var description: String { "a server of libSQL" }
}
