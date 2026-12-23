import DBCore
import Foundation

/// Who asks Google for a token.
struct GoogleLogin: Sendable {
    struct User: Sendable, Redacted {
        let clientID: String, clientSecret: String, refreshToken: String
        var description: String { "login of gcloud" }
    }
    enum Source: Sendable { case key(ServiceAccountKey), user(User) }

    var source: Source
    var impersonatedAccount: String?
    var quotaProject: String?

    init(source: Source) { self.source = source }

    private static let maximumFileSize = 1 << 20

    /// The Application Default Credentials. Nothing in the file can say where to send what.
    init(file: URL) throws(DBError) {
        var status = stat()
        let path = file.path(percentEncoded: false)
        guard stat(path, &status) == 0 else {
            throw .authentication("There is no login of the Google Cloud CLI on this Mac. Run “\(GoogleCredentials.loginCommand)”.")
        }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= Self.maximumFileSize, let data = FileManager.default.contents(atPath: path),
              let content = try? JSONDecoder().decode(File.self, from: data) else { throw Self.unreadable }
        switch content.type {
        case "impersonated_service_account":
            guard let inner = content.source_credentials, let address = content.service_account_impersonation_url else { throw Self.unreadable }
            guard content.delegates?.isEmpty != false else {
                throw .unsupported("The login of the Google Cloud CLI goes through several service accounts, which this app does not support.")
            }
            source = try Self.source(of: inner)
            impersonatedAccount = try Self.account(in: address)
            quotaProject = content.quota_project_id ?? inner.quota_project_id
        default:
            source = try Self.source(of: content.credentials)
            quotaProject = content.quota_project_id
        }
    }

    private static let unreadable = DBError.authentication("The login of the Google Cloud CLI could not be read. Run “\(GoogleCredentials.loginCommand)”.")

    private static func source(of credentials: Credentials) throws(DBError) -> Source {
        switch credentials.type {
        case "authorized_user":
            guard let id = credentials.client_id, let secret = credentials.client_secret, let token = credentials.refresh_token else { throw unreadable }
            return .user(User(clientID: id, clientSecret: secret, refreshToken: token))
        case "service_account":
            guard let email = credentials.client_email, let key = credentials.private_key else { throw unreadable }
            return .key(ServiceAccountKey(email: email, keyID: credentials.private_key_id ?? "", privateKey: key))
        case "external_account_authorized_user", "external_account":
            throw .unsupported("The login of the Google Cloud CLI comes from the identity provider of your company, which this app does not support yet. "
                + "Use the key of a service account.")
        default:
            throw .unsupported("The login of the Google Cloud CLI has a type that this app does not support. Run “\(GoogleCredentials.loginCommand)”.")
        }
    }

    /// Only the name. The address itself is not used.
    private static func account(in address: String) throws(DBError) -> String {
        guard let start = address.range(of: "/serviceAccounts/"), let end = address.range(of: ":generateAccessToken", range: start.upperBound..<address.endIndex),
              case let account = String(address[start.upperBound..<end.lowerBound]), isServiceAccount(account) else { throw unreadable }
        return account
    }

    /// Also makes it safe as part of a path.
    static func isServiceAccount(_ email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, email.utf8.count <= 256, parts[1].hasSuffix(".gserviceaccount.com") else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && !part.hasPrefix(".") && !part.contains("..") && part.utf8.allSatisfy {
                (0x61...0x7A).contains($0) || (0x41...0x5A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x2E || $0 == 0x5F
            }
        }
    }

    // Names as in the file.
    private struct Credentials: Decodable {
        var type: String
        var client_id: String?, client_secret: String?, refresh_token: String?
        var client_email: String?, private_key: String?, private_key_id: String?
        var quota_project_id: String?
    }

    private struct File: Decodable {
        let credentials: Credentials
        let source_credentials: Credentials?, service_account_impersonation_url: String?, delegates: [String]?
        var type: String { credentials.type }
        var quota_project_id: String? { credentials.quota_project_id }

        private enum Keys: String, CodingKey { case source_credentials, service_account_impersonation_url, delegates }
        init(from decoder: any Decoder) throws {
            credentials = try Credentials(from: decoder)
            let container = try decoder.container(keyedBy: Keys.self)
            source_credentials = try container.decodeIfPresent(Credentials.self, forKey: .source_credentials)
            service_account_impersonation_url = try container.decodeIfPresent(String.self, forKey: .service_account_impersonation_url)
            delegates = try container.decodeIfPresent([String].self, forKey: .delegates)
        }
    }
}

/// An answer of Google that is not a token.
struct GoogleFailure {
    private let status: Int
    private let code: String
    private let message: String?

    init(_ response: HTTPResponse) {
        status = response.status
        // OAuth: `{"error": "invalid_grant", "error_description": …}`. The rest of the services: `{"error": {"status": …, "message": …}}`.
        let body = try? JSONDecoder().decode(Body.self, from: response.body)
        code = body?.code ?? ""
        message = body?.message.flatMap(ToolMessage.clean)
    }

    func error(_ login: GoogleLogin) -> DBError {
        let isUser = if case .user = login.source { true } else { false }
        switch code {
        case "invalid_scope":
            guard isUser else { return .unsupported("Google does not give this permission to the service account.") }
            return .unsupported("Your login of the Google Cloud CLI does not include this permission. Run “\(GoogleCredentials.loginCommand)”.")
        case "invalid_grant" where isUser, "invalid_rapt" where isUser:
            return .authentication("Your login of the Google Cloud CLI is not valid anymore. Run “\(GoogleCredentials.loginCommand)”.")
        case "invalid_grant":
            return .authentication("Google rejected the key of the service account. It may be deleted, or the clock of this Mac may be wrong. \(message ?? "")"
                .trimmingCharacters(in: .whitespaces))
        default:
            return .authentication("Google did not give access: \(message ?? "it answered with status \(status).")")
        }
    }

    func impersonationError(_ account: String) -> DBError {
        guard status == 403 || status == 404 else {
            return .authentication("Google did not let act as “\(account)”: \(message ?? "it answered with status \(status).")")
        }
        return .authentication("Your account cannot act as “\(account)”. It needs the role Service Account Token Creator on it. \(message ?? "")"
            .trimmingCharacters(in: .whitespaces))
    }

    private struct Body: Decodable {
        let code: String?, message: String?
        private enum Keys: String, CodingKey { case error, error_description, status, message }
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            if let nested = try? container.nestedContainer(keyedBy: Keys.self, forKey: .error) {
                code = try? nested.decode(String.self, forKey: .status)
                message = try? nested.decode(String.self, forKey: .message)
            } else {
                code = try? container.decode(String.self, forKey: .error)
                message = try? container.decode(String.self, forKey: .error_description)
            }
        }
    }
}
