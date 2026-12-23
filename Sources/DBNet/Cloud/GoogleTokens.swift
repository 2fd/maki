import CryptoKit
import DBCore
import Foundation
import Security

/// Lets a program use the services of Google for about an hour.
public struct GoogleAccessToken: Sendable, Redacted {
    public let value: String
    public let expiration: Date
    /// What Google says that it allows, which can be more than what was asked for. `nil` when Google did not say.
    public let scopes: Set<String>?
    /// For the header `X-Goog-User-Project`, when the user logs in as a person.
    public let quotaProject: String?

    public init(value: String, expiration: Date, scopes: Set<String>?, quotaProject: String? = nil) {
        self.value = value
        self.expiration = expiration
        self.scopes = scopes
        self.quotaProject = quotaProject
    }

    /// Whether Google confirmed that it allows nothing else, apart from knowing who the user is. `false` when it is not known.
    public func isLimited(to allowed: Set<String>) -> Bool {
        guard let scopes, !scopes.isEmpty else { return false }
        return scopes.subtracting(allowed).allSatisfy { GoogleScope.identity.contains($0) }
    }

    public var description: String { "access token of Google" }
}

public enum GoogleScope {
    public static let cloudPlatform = "https://www.googleapis.com/auth/cloud-platform"
    public static let bigQuery = "https://www.googleapis.com/auth/bigquery"
    public static let bigQueryReadOnly = "https://www.googleapis.com/auth/bigquery.readonly"
    static let identity: Set = ["openid", "email", "profile", "https://www.googleapis.com/auth/userinfo.email", "https://www.googleapis.com/auth/userinfo.profile"]
}

/// Gets access tokens of Google for a service account, for the login of the user in `gcloud`, or for a service account that one of them acts
/// as (BQ-1). It keeps them in memory until shortly before they expire.
///
/// It only talks to two hosts of Google, whatever the files of the credentials say.
public final class GoogleTokens: Sendable {
    /// For the whole app, so that the sessions that open at the same time share one token.
    public static let shared = GoogleTokens()

    static let tokenAddress = URL(string: "https://oauth2.googleapis.com/token")!
    static let informationAddress = URL(string: "https://oauth2.googleapis.com/tokeninfo")!
    static let accountsAddress = URL(string: "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/")!

    private let exchange: any HTTPExchanging
    private let loginFile: URL
    private let now: @Sendable () -> Date
    private let tokens: TokenCache<Data, GoogleAccessToken>

    /// - Parameters: Only replaced by tests. `loginFile` is the one of the Application Default Credentials.
    public init(exchange: any HTTPExchanging = HTTPClient(hosts: HTTPHosts(["oauth2.googleapis.com", "iamcredentials.googleapis.com"])),
                loginFile: URL = .homeDirectory.appending(path: ".config/gcloud/application_default_credentials.json"),
                now: @escaping @Sendable () -> Date = { .now }) {
        self.exchange = exchange
        self.loginFile = loginFile
        self.now = now
        tokens = TokenCache(now: now)
    }

    /// - Parameter scopes: What the token has to allow. Look at `GoogleAccessToken.scopes` for what it does allow.
    /// - Throws: `DBError.unsupported` when this login cannot give those scopes, as the normal one of `gcloud` with `bigquery.readonly`.
    ///   `.authentication` for the rest.
    public func token(for credentials: GoogleCredentials, scopes: Set<String>) async throws -> GoogleAccessToken {
        guard !scopes.isEmpty else { throw DBError.authentication("A token of Google needs to say what it is for.") }
        var login = switch credentials.source {
        case .serviceAccount(let key): GoogleLogin(source: .key(key))
        case .authorizedUser: try GoogleLogin(file: loginFile)
        }
        if let account = credentials.impersonatedAccount {
            guard GoogleLogin.isServiceAccount(account) else {
                throw DBError.authentication("“\(ServerText.clean(account, limit: 100))” is not the email of a service account.")
            }
            login.impersonatedAccount = account
        }
        if let project = credentials.quotaProject { login.quotaProject = project }
        return try await tokens.token(for: Self.key(login, scopes)) { [login] in
            let token = try await self.request(login, scopes)
            return (token, token.expiration.addingTimeInterval(-300))
        }
    }

    /// Call it when a service did not accept the token, so that the next one is new.
    public func forget(_ token: GoogleAccessToken) { tokens.forget { $0.value == token.value } }

    /// A hash, so that the secret of the user has no other copy here.
    private static func key(_ login: GoogleLogin, _ scopes: Set<String>) -> Data {
        let secrets = switch login.source {
        case .key(let key): ["key", key.email, key.keyID, key.privateKey]
        case .user(let user): ["user", user.clientID, user.clientSecret, user.refreshToken]
        }
        var hash = SHA256()
        for part in secrets + [login.impersonatedAccount ?? "", login.quotaProject ?? ""] + scopes.sorted() {
            // With its length, so that two lists never give the same bytes.
            hash.update(data: Data("\(part.utf8.count):\(part)".utf8))
        }
        return Data(hash.finalize())
    }

    // MARK: Asking

    private func request(_ login: GoogleLogin, _ scopes: Set<String>) async throws -> GoogleAccessToken {
        guard let account = login.impersonatedAccount else { return try await confirmed(try await directToken(login, scopes), scopes, login) }
        let source = try await directToken(login, [GoogleScope.cloudPlatform])
        return try await confirmed(try await impersonate(account, source, login, scopes), scopes, login)
    }

    private struct Answer { let value: String; let expiration: Date; let scopes: Set<String>? }

    private func directToken(_ login: GoogleLogin, _ scopes: Set<String>) async throws -> Answer {
        let start = now()
        let form: [(String, String)]
        switch login.source {
        case .key(let key):
            form = [("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"), ("assertion", try GoogleAssertion.make(key, scopes, at: start))]
        case .user(let user):
            form = [("grant_type", "refresh_token"), ("client_id", user.clientID), ("client_secret", user.clientSecret),
                    ("refresh_token", user.refreshToken), ("scope", scopes.sorted().joined(separator: " "))]
        }
        let response = try await exchange.send(Self.request(Self.tokenAddress, form: form))
        guard response.status == 200, let answer = try? JSONDecoder().decode(TokenAnswer.self, from: response.body), !answer.access_token.isEmpty else {
            throw GoogleFailure(response).error(login)
        }
        let lifetime = TimeInterval(min(max(answer.expires_in ?? 0, 0), 43_200))
        return Answer(value: answer.access_token, expiration: start.addingTimeInterval(lifetime), scopes: answer.scope.map(Self.set))
    }

    private func impersonate(_ account: String, _ source: Answer, _ login: GoogleLogin, _ scopes: Set<String>) async throws -> Answer {
        let start = now()
        var headers = ["Content-Type": "application/json"]
        if case .user = login.source, let project = login.quotaProject { headers["X-Goog-User-Project"] = project }
        let body = try JSONEncoder().encode(["scope": scopes.sorted()])
        let response = try await exchange.send(HTTPRequest(.post, Self.accountsAddress.appending(path: "\(account):generateAccessToken"), headers: headers,
                                                           bearerToken: source.value, body: body, responseLimit: 1 << 20))
        guard response.status == 200, let answer = try? JSONDecoder().decode(ImpersonationAnswer.self, from: response.body), !answer.accessToken.isEmpty else {
            throw GoogleFailure(response).impersonationError(account)
        }
        let expiration = (try? Date(answer.expireTime, strategy: .iso8601)) ?? start
        return Answer(value: answer.accessToken, expiration: min(expiration, start.addingTimeInterval(43_200)), scopes: nil)
    }

    /// Only some answers have the scopes. For the others, there is a place to ask.
    private func confirmed(_ answer: Answer, _ requested: Set<String>, _ login: GoogleLogin) async throws -> GoogleAccessToken {
        var scopes = answer.scopes
        if scopes == nil {
            do {
                let response = try await exchange.send(Self.request(Self.informationAddress, form: [("access_token", answer.value)]))
                if response.status == 200 { scopes = (try? JSONDecoder().decode(InformationAnswer.self, from: response.body))?.scope.map(Self.set) }
            } catch DBError.cancelled {
                throw DBError.cancelled
            } catch {
                // The token is good. That nobody confirmed its scopes is in the result.
            }
        }
        if let scopes, !requested.isSubset(of: scopes), !scopes.contains(GoogleScope.cloudPlatform) {
            throw DBError.unsupported("Google gave a token that does not allow what this connection needs. Check the permissions of the account.")
        }
        var project: String?
        if case .user = login.source { project = login.quotaProject }
        return GoogleAccessToken(value: answer.value, expiration: answer.expiration, scopes: scopes, quotaProject: project)
    }

    private static func set(_ scopes: String) -> Set<String> { Set(scopes.split(separator: " ").map(String.init)) }

    private static func request(_ url: URL, form: [(String, String)]) -> HTTPRequest {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let body = form.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&")
        return HTTPRequest(.post, url, headers: ["Content-Type": "application/x-www-form-urlencoded"], body: Data(body.utf8), responseLimit: 1 << 20)
    }
}

private struct TokenAnswer: Decodable { let access_token: String; let expires_in: Int?; let scope: String? }
private struct ImpersonationAnswer: Decodable { let accessToken: String; let expireTime: String }
private struct InformationAnswer: Decodable { let scope: String? }

/// The signed request of a service account (RFC 7523).
enum GoogleAssertion {
    private struct Header: Encodable { let alg = "RS256", typ = "JWT"; let kid: String }
    private struct Claims: Encodable { let iss: String, scope: String, aud: String, iat: Int, exp: Int }

    static func make(_ key: ServiceAccountKey, _ scopes: Set<String>, at date: Date) throws(DBError) -> String {
        let secret: SecKey
        do { secret = try PrivateKey.load(Data(key.privateKey.utf8), passphrase: nil) } catch {
            throw .authentication("The private key of the service account could not be read. Use the JSON file as Google gives it.")
        }
        let start = Int(date.timeIntervalSince1970)
        let claims = Claims(iss: key.email, scope: scopes.sorted().joined(separator: " "), aud: GoogleTokens.tokenAddress.absoluteString, iat: start, exp: start + 3600)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let header = try? encoder.encode(Header(kid: key.keyID)), let body = try? encoder.encode(claims) else {
            throw .authentication("The key of the service account is not valid.")
        }
        let message = "\(encoded(header)).\(encoded(body))"
        guard let signature = SecKeyCreateSignature(secret, .rsaSignatureMessagePKCS1v15SHA256, Data(message.utf8) as CFData, nil) else {
            throw .authentication("The private key of the service account cannot sign. Google uses RSA keys.")
        }
        return "\(message).\(encoded(signature as Data))"
    }

    private static func encoded(_ data: Data) -> String {
        data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }
}
