import DBCore
import DBNet
import Foundation
import Synchronization

/// The API of Cloudflare for one database. Each request stands alone: there are no sessions, no transactions of several requests and no way to
/// stop what already runs (D1-2). Nothing is sent twice.
final class D1Service: Sendable {
    static let address = URL(string: "https://api.cloudflare.com/client/v4")!
    /// The answer with the largest result that D1 gives, 50 MB, takes more in JSON.
    static let responseLimit = 128 << 20
    /// D1 stops a query after 30 seconds. The rest is for the network.
    static let requestTimeout = Duration.seconds(60)

    private let http: any HTTPExchanging
    /// For the files of a restore. It must not send them anywhere but to the storage of Cloudflare.
    let storage: (any HTTPExchanging)?
    private let root: URL
    private let token: String
    private let room = Mutex<Room?>(nil)

    init(_ database: D1Database, token: String?, http: any HTTPExchanging, storage: (any HTTPExchanging)? = nil, address: URL = D1Service.address) throws(DBError) {
        guard database.accountID.utf8.count == 32, database.accountID.utf8.allSatisfy(Self.isHexadecimal) else {
            throw .connection("The account ID is not valid. It has 32 digits and letters from a to f.")
        }
        guard database.databaseID.utf8.count == 36, UUID(uuidString: database.databaseID) != nil else {
            throw .connection("The database ID is not valid. It is not the name: copy the ID from the page of the database.")
        }
        guard let token, !token.isEmpty else { throw .authentication("Type an API token of Cloudflare with the permission D1 Read, or D1 Edit to change data.") }
        // They open everything that the user has, and this is not the place for them (D1-1).
        let isGlobalKey = token.hasPrefix("cfk_") || ((37...45).contains(token.utf8.count) && token.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        guard !isGlobalKey else { throw .authentication("This is a Global API Key of Cloudflare, which opens the whole account. Create an API token with only the D1 permission.") }
        self.http = http
        self.storage = storage
        self.token = token
        root = address.appending(path: "accounts/\(database.accountID)/d1/database/\(database.databaseID)")
    }

    private static func isHexadecimal(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte | 0x20) }

    // MARK: Statements

    private struct Query: Encodable {
        var batch: [D1Statement]
        private enum CodingKeys: String, CodingKey { case batch, sql, params }
        func encode(to encoder: any Encoder) throws {
            guard batch.count == 1 else {
                var container = encoder.container(keyedBy: CodingKeys.self)
                return try container.encode(batch, forKey: .batch)
            }
            try batch[0].encode(to: encoder)
        }
    }

    /// One result for each statement. D1 runs several as one group: if one fails, it saves nothing.
    /// - Parameters:
    ///   - mayWrite: Then, what is not known to have failed is `DBError.outcomeUnknown`.
    ///   - readsOnly: The session has to change nothing, whoever wrote the statements. If D1 says that one did, it throws the alarm of D1-2.
    func run(_ statements: [D1Statement], mayWrite: Bool, readsOnly: Bool, timeout: Duration? = nil, rowLimit: Int? = nil) async throws -> [D1Result] {
        let results = try await call(.post, "raw", body: Query(batch: statements), mayWrite: mayWrite, timeout: timeout) { try D1Result.list(&$0, rowLimit: rowLimit) }
        guard results.count == statements.count else {
            let message = "D1 took what it got for \(counted(results.count, "statement")), and it was \(statements.count)."
            throw mayWrite ? DBError.outcomeUnknown("\(message) Check what it changed.") : .protocolViolation(message)
        }
        if let failed = results.first(where: { !$0.isSuccess || $0.error != nil }) {
            throw failure(of: [.init(code: nil, message: failed.error ?? "D1 did not run the statement.")], status: 200, headers: [:], mayWrite: mayWrite)
        }
        if readsOnly { try results.forEach(Self.checkNothingWasWritten) }
        return results
    }

    /// The check of this app failed, or the one of Cloudflare. D1 only says it when the change is done, so this is an alarm and not a control.
    private static func checkNothingWasWritten(_ result: D1Result) throws {
        let written = result.rowsWritten ?? 0
        guard written > 0 || result.changedDatabase else { return }
        throw DBError.server(ServerError(message: "D1 says that this statement changed the database\(written > 0 ? " (\(counted(written, "row")) written)" : ""), although it should only read. "
            + "The change is already saved. Check the database, and use a token with only D1 Read.", code: ServerError.readChangedDatabase))
    }

    // MARK: Requests

    private struct NoBody: Encodable {}

    func get<Value>(_ path: String, result read: @escaping (inout JSONReader) throws -> Value) async throws -> Value {
        try await call(.get, path, body: nil as NoBody?, mayWrite: false, timeout: nil, result: read)
    }

    func call<Value>(_ method: HTTPRequest.Method, _ path: String, body: (some Encodable)?, mayWrite: Bool, timeout: Duration?,
                     result read: (inout JSONReader) throws -> Value) async throws -> Value {
        let (reply, status, headers) = try await exchange(method, path, body: body, mayWrite: mayWrite, timeout: timeout, result: read)
        if reply.isSuccess, (200..<300).contains(status) {
            if let result = reply.result { return result }
            if mayWrite { throw DBError.outcomeUnknown("Cloudflare did not say what the change did. It may have been made.") }
        }
        throw failure(of: reply.errors, status: status, headers: headers, mayWrite: mayWrite)
    }

    /// Any answer of the API, also the ones that refuse.
    func exchange<Value>(_ method: HTTPRequest.Method, _ path: String, body: (some Encodable)?, mayWrite: Bool, timeout: Duration?,
                         result read: (inout JSONReader) throws -> Value) async throws -> (reply: D1Reply<Value>, status: Int, headers: [String: String]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let limit = timeout.map { min($0, .seconds(86_400)) } ?? Self.requestTimeout
        let request = HTTPRequest(method, root.appending(path: path), headers: ["Content-Type": "application/json", "Accept": "application/json"], bearerToken: token,
                                  body: try body.map { try encoder.encode($0) }, timeout: limit, responseLimit: Self.responseLimit)
        if Task.isCancelled { throw DBError.cancelled }
        let start = ContinuousClock.now, response: HTTPResponse
        do { response = try await http.send(request) } catch { throw Self.explain(error.asDBError, mayWrite: mayWrite, isLate: start.duration(to: .now) >= limit) }
        note(response.headers)

        do { return (try D1Reply(response.body, result: read), response.status, response.headers) } catch let error as DBError { throw error } catch {
            if mayWrite, response.status < 400 || response.status >= 500 { throw DBError.outcomeUnknown("Cloudflare sent an answer that is not complete. It is not known if the change was made.") }
            if response.status == 429 { throw failure(of: [], status: 429, headers: response.headers, mayWrite: mayWrite) }
            throw DBError.protocolViolation("Cloudflare sent an answer that this app cannot read (status \(response.status)). Check the proxy or the firewall of your network.")
        }
    }

    /// What the network says, for a request that changes something and for one that does not.
    private static func explain(_ error: DBError, mayWrite: Bool, isLate: Bool) -> DBError {
        switch error {
        case .outcomeUnknown(let message) where mayWrite: .outcomeUnknown("\(message) It is not known if D1 made the change.")
        case .cancelled where mayWrite: .outcomeUnknown("The request was stopped, but D1 may have made the change: it does not stop what already runs.")
        case .outcomeUnknown(let message): isLate ? .timeout(message) : .connection(message)
        default: error
        }
    }

    // MARK: Failures

    enum Code { static let forbidden = 10_000, notFound = 7404, wrongAccount = 7403, noRoute = 7003, overloaded = 7429, statement = 7500 }

    /// https://developers.cloudflare.com/d1/observability/debug-d1/
    private func failure(of errors: [D1Failure], status: Int, headers: [String: String], mayWrite: Bool) -> DBError {
        let code = errors.first?.code
        let message = errors.map(\.message).joined(separator: " ").hiding([token]).printable(limit: 2000)
        if code == Code.forbidden || (status == 401 && code != Code.statement) {
            return .authentication("Cloudflare did not accept the token for this. It needs the permission D1 Read, or D1 Edit to change data. \(message)".trimmingCharacters(in: .whitespaces))
        }
        switch code {
        case Code.wrongAccount: return .authentication("The token cannot use D1 in this account. Check the account ID and the token. \(message)".trimmingCharacters(in: .whitespaces))
        case Code.notFound: return .connection("There is no D1 database with this ID in the account.")
        case Code.noRoute: return .connection("Cloudflare does not know this account ID or this database ID.")
        case Code.overloaded: return .server(ServerError(message: "D1 has too many requests for this database now. Try again in a moment. \(message)", code: String(Code.overloaded)))
        default: break
        }
        if status == 429 { return .server(ServerError(message: "Cloudflare does not take more requests from this user \(Self.wait(headers)). Each user can make 1,200 in 5 minutes, "
            + "and the ones of the dashboard and of other tools count too.", code: "429")) }

        guard let match = message.wholeMatch(of: /(?:D1_ERROR: )?(.*?):? ?(SQLITE_[A-Z_]+)\.?/) else {
            // Something happened to the database and not to the statement.
            let isDoubtful = status >= 500 || Self.accidents.contains { message.localizedCaseInsensitiveContains($0) }
            if mayWrite, isDoubtful { return .outcomeUnknown("D1 failed, and it is not known if the change was made: \(message)") }
            var error = ServerError(message: message.isEmpty ? "Cloudflare cannot answer now (status \(status))." : message, code: code.map(String.init))
            if message.localizedCaseInsensitiveContains("permission") { error.hint = "The token may have only D1 Read. To change data, it needs D1 Edit." }
            return .server(error)
        }
        return .server(ServerError(message: String(match.1), code: String(match.2)))
    }

    private static let accidents = ["network connection lost", "object to be reset", "code was updated", "internal error", "transient issue", "exceeded timeout", "timed out"]

    private static func wait(_ headers: [String: String]) -> String {
        guard let seconds = headers["retry-after"].flatMap({ Int($0) }), seconds > 0 else { return "for up to 5 minutes" }
        return seconds < 100 ? "for \(counted(seconds, "second"))" : "for \(counted((seconds + 59) / 60, "minute"))"
    }

    // MARK: Room for more requests

    /// `Ratelimit: "default";r=50;t=30`
    private struct Room { let requests: Int; let reset: ContinuousClock.Instant }

    private func note(_ headers: [String: String]) {
        guard let text = headers["ratelimit"], let left = text.firstMatch(of: /r=(\d{1,9})/).flatMap({ Int($0.1) }),
              let seconds = text.firstMatch(of: /t=(\d{1,5})/).flatMap({ Int($0.1) }) else { return }
        room.withLock { $0 = Room(requests: left, reset: .now + .seconds(min(seconds, 600))) }
    }

    /// For work with many requests: it leaves some for the user, whose dashboard would stop working too.
    func waitForRoom() async throws {
        guard let room = room.withLock({ $0 }), (room.requests < 100), (room.reset > ContinuousClock.now) else { return }
        do { try await Task.sleep(until: room.reset) } catch { throw DBError.cancelled }
    }
}

extension DBError {
    /// The rows were too many, or too large, for one answer. Fewer of them can fit.
    var isAboutSize: Bool {
        switch self {
        case .server(let error): error.message.contains("maximum response size") || error.code == "RESPONSE_TOO_LARGE"
        // Of `HTTPClient`.
        case .connection(let message): message.contains("which is the limit")
        default: false
        }
    }
}

extension D1Service: Redacted {
    var description: String { "Cloudflare D1" }
}
