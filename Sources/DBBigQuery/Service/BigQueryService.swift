import DBCore
import DBNet
import Foundation
import Synchronization

/// The REST API of BigQuery with the tokens of one session. https://docs.cloud.google.com/bigquery/docs/reference/rest
///
/// A read-only session has two tokens. The one that cannot write runs the statements and reads the data. The other one only does what BigQuery
/// does not let the first do, and none of it changes data: trials of statements, and stopping a job.
final class BigQueryService: Sendable {
    enum Role: Sendable, Hashable { case reading, managing }

    static let host = "bigquery.googleapis.com"

    private struct State {
        var tokens: [Role: GoogleAccessToken] = [:]
        var guarantee = ReadOnlyGuarantee.unchecked
    }

    let place: BigQueryProject
    let isReadOnly: Bool
    private let credentials: GoogleCredentials
    private let exchange: any HTTPExchanging
    private let tokens: GoogleTokens
    private let state = Mutex(State())

    init(place: BigQueryProject, credentials: GoogleCredentials, isReadOnly: Bool, exchange: any HTTPExchanging, tokens: GoogleTokens) {
        self.place = place
        self.credentials = credentials
        self.isReadOnly = isReadOnly
        self.exchange = exchange
        self.tokens = tokens
    }

    /// Of the token that is in use.
    var guarantee: ReadOnlyGuarantee { state.withLock { $0.guarantee } }

    // MARK: Asking

    /// Nothing that goes through here changes anything.
    func get<Value: Sendable>(_ path: [String], _ query: [String: String?] = [:], timeout: Duration = .seconds(30), limit: Int = 64 << 20,
                              read: @Sendable (Reply) throws -> Value) async throws -> Value {
        let request = HTTPRequest(.get, try Self.url(path, query), timeout: timeout, responseLimit: limit)
        return try read(Reply(try await send(request, as: .reading)))
    }

    /// - Throws: `DBError.outcomeUnknown` if the service may have got it.
    func post<Value: Sendable>(_ path: [String], _ query: [String: String?] = [:], _ body: some Encodable, as role: Role, timeout: Duration = .seconds(30),
                               limit: Int = 64 << 20, read: @Sendable (Reply) throws -> Value) async throws -> Value {
        let request = HTTPRequest(.post, try Self.url(path, query), headers: ["Content-Type": "application/json"], body: try JSONEncoder().encode(body), timeout: timeout, responseLimit: limit)
        return try read(Reply(try await send(request, as: role)))
    }

    /// The same for what has no effects, where a lost answer is one more failed connection.
    func ask<Value: Sendable>(_ path: [String], _ body: some Encodable, as role: Role, timeout: Duration = .seconds(30), limit: Int = 64 << 20,
                              read: @Sendable (Reply) throws -> Value) async throws -> Value {
        do { return try await post(path, [:], body, as: role, timeout: timeout, limit: limit, read: read) } catch DBError.outcomeUnknown(let message) {
            throw DBError.connection(message)
        }
    }

    private func send(_ request: HTTPRequest, as role: Role) async throws -> Data {
        var isLastTry = false
        while true {
            let token = try await token(for: role)
            let response = try await exchange.send(Self.authorized(request, token))
            if (200..<300).contains(response.status) { return response.body }
            // It did nothing without a login, so it can be asked again, also to write.
            if response.status == 401, !isLastTry {
                isLastTry = true
                forget(token)
                continue
            }
            throw ServiceFailure(response).error
        }
    }

    private static func authorized(_ request: HTTPRequest, _ token: GoogleAccessToken) -> HTTPRequest {
        var request = request
        request.bearerToken = token.value
        if let project = token.quotaProject { request.headers["X-Goog-User-Project"] = project }
        return request
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let pathCharacters = unreserved.union(CharacterSet(charactersIn: ":"))

    static func url(_ path: [String], _ query: [String: String?]) throws(DBError) -> URL {
        var parts: [String] = []
        for part in path {
            // The names of an agent get here, and these would go to another address.
            guard !part.isEmpty, part != ".", part != "..", let text = part.addingPercentEncoding(withAllowedCharacters: pathCharacters) else {
                throw .unsupported("“\(part.prefix(100))” is not a name that BigQuery can have.")
            }
            parts.append(text)
        }
        let items = query.sorted { $0.key < $1.key }.compactMap { name, value in
            value?.addingPercentEncoding(withAllowedCharacters: unreserved).map { "\(name)=\($0)" }
        }
        guard let url = URL(string: "https://\(host)/bigquery/v2/\(parts.joined(separator: "/"))" + (items.isEmpty ? "" : "?\(items.joined(separator: "&"))")) else {
            throw .unsupported("BigQuery has no address for that name.")
        }
        return url
    }

    // MARK: Tokens

    private func token(for role: Role) async throws -> GoogleAccessToken {
        do { return try await heldToken(for: isReadOnly ? role : .managing) } catch DBError.outcomeUnknown(let message) {
            // Of the request for a token. What the token was for never left.
            throw DBError.connection(message)
        }
    }

    private func heldToken(for role: Role) async throws -> GoogleAccessToken {
        if let token = state.withLock({ $0.tokens[role] }), token.expiration.timeIntervalSinceNow > 60 { return token }
        let token: GoogleAccessToken
        switch role {
        case .managing: token = try await managingToken()
        case .reading:
            token = try await tokens.token(for: credentials, scopes: [GoogleScope.bigQueryReadOnly])
            // Each new one, because the login of `gcloud` can be another by now.
            let guarantee = try await check(token)
            state.withLock { $0.guarantee = guarantee }
        }
        state.withLock { $0.tokens[role] = token }
        return token
    }

    /// The login of a person usually has only the scope that includes all the others.
    private func managingToken() async throws -> GoogleAccessToken {
        do { return try await tokens.token(for: credentials, scopes: [GoogleScope.bigQuery]) } catch DBError.unsupported {}
        do { return try await tokens.token(for: credentials, scopes: [GoogleScope.cloudPlatform]) } catch DBError.unsupported(let message) where isReadOnly {
            throw DBError.unsupported("This login cannot ask BigQuery which views and functions a query uses, so the app cannot check it. \(message)")
        }
    }

    private func forget(_ token: GoogleAccessToken) {
        tokens.forget(token)
        state.withLock { state in state.tokens = state.tokens.filter { $0.value.value != token.value } }
    }

    // MARK: Read-only

    /// Makes sure that `token` cannot write (BQ-4): Google says what it allows, and BigQuery has to refuse the trial of a job, which it only
    /// takes from tokens that can write. The trial is free and changes nothing.
    /// - Throws: when the token can write, and when nobody says that it cannot.
    private func check(_ token: GoogleAccessToken) async throws -> ReadOnlyGuarantee {
        let isConfirmed = token.isLimited(to: [GoogleScope.bigQueryReadOnly])
        guard isConfirmed || token.scopes?.isEmpty != false else { throw Self.canWrite }
        let body = JobRequest(project: place.payingProject, location: place.location, configuration: .init(query: .init(query: "SELECT 1"), dryRun: true))
        let request = HTTPRequest(.post, try Self.url(["projects", place.payingProject, "jobs"], [:]), headers: ["Content-Type": "application/json"], body: try JSONEncoder().encode(body))
        let response = try await exchange.send(Self.authorized(request, token))
        if (200..<300).contains(response.status) { throw Self.canWrite }
        let failure = ServiceFailure(response)
        if response.status == 401 {
            forget(token)
            throw failure.error
        }
        switch (isConfirmed, failure.isAboutScopes) {
        case (true, true): return .server(reason: "BigQuery refuses every change with the token of this session. The app checked it when it connected.")
        case (false, true): return .app(reason: "BigQuery refused a change that the app tried, but Google did not confirm what the token of this session allows. The app blocks changes too.")
        case (true, false): return .app(reason: "Google says that the token of this session only reads, but the app could not check that BigQuery refuses changes. The app blocks them too.")
        case (false, false): throw DBError.unsupported("The app could not check that this login is read-only, so it did not connect. \(failure.error.localizedDescription)")
        }
    }

    private static let canWrite = DBError.unsupported("""
        Google gave a token that can also write, so this session would not be read-only. Use the key of a service account, or act as one with the login of gcloud.
        """)
}
