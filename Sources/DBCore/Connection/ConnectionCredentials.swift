import Foundation

/// How a connection logs in when it is not with the user and password, or token, that it stores.
///
/// The app keeps no general cloud credentials (D15): the logins of `aws` and `gcloud` are asked for in every connection, and what they
/// answer is never stored.
public enum Authentication: Codable, Sendable, Hashable {
    /// Aurora and RDS: the CLI `aws` makes the password.
    case awsIAM(AWSIdentity)
    /// Cloud SQL: the CLI `gcloud` makes the password. AlloyDB needs a token of another kind, which this app does not ask for.
    case googleIAM(GoogleIdentity)
    /// BigQuery.
    case google(GoogleCredentials)
}

public struct AWSIdentity: Codable, Sendable, Hashable {
    /// `nil` is the default of the CLI, for both.
    public var profile: String?
    public var region: String?
    public init(profile: String? = nil, region: String? = nil) { self.profile = profile; self.region = region }
}

public struct GoogleIdentity: Codable, Sendable, Hashable {
    /// Email of one of the accounts of `gcloud`. `nil` is the active one.
    public var account: String?
    public init(account: String? = nil) { self.account = account }
}

public struct GoogleCredentials: Codable, Sendable, Hashable {
    public enum Source: Codable, Sendable, Hashable {
        case serviceAccount(ServiceAccountKey)
        /// The login of the user in `gcloud` (Application Default Credentials). It is read from there each time, and never stored.
        case authorizedUser
    }
    public var source: Source
    /// Email of the service account that `source` acts as.
    public var impersonatedAccount: String?
    /// The project whose quota pays for the calls, for `authorizedUser`.
    public var quotaProject: String?
    public init(source: Source, impersonatedAccount: String? = nil, quotaProject: String? = nil) {
        self.source = source
        self.impersonatedAccount = impersonatedAccount
        self.quotaProject = quotaProject
    }

    /// What the user runs once for `authorizedUser`. A session that only reads asks for `bigquery.readonly` alone (BQ-4), and Google gives it only to
    /// a login that asked for it. `--scopes` takes the place of the ones that `gcloud` asks for by itself, so they are here too: other tools use
    /// the same login.
    public static let loginCommand = "gcloud auth application-default login --scopes=openid,"
        + ["userinfo.email", "cloud-platform", "sqlservice.login", "bigquery.readonly"].map { "https://www.googleapis.com/auth/\($0)" }.joined(separator: ",")
}

/// What matters of the JSON file of a Google service account. Its URLs are not here, because nobody must follow them (BQ-1).
public struct ServiceAccountKey: Codable, Sendable, Hashable, Redacted {
    public var email: String
    public var keyID: String
    /// PEM, as in the file.
    public var privateKey: String
    public init(email: String, keyID: String, privateKey: String) {
        self.email = email
        self.keyID = keyID
        self.privateKey = privateKey
    }
    public var description: String { "key of a service account" }
}

/// Certificate of the client for TLS (PG-1). It is stored as data and not as a path: the files may move, and others can change them.
public struct ClientIdentity: Codable, Sendable, Hashable, Redacted {
    public enum Format: String, Codable, Sendable { case pem, pkcs12 }
    public var format: Format
    /// PEM: the certificate, and the ones that sign it if there are any. PKCS#12: the whole file.
    public var certificate: Data
    /// PEM. `nil` when the key is in `certificate` too, as in PKCS#12 and in the file that Atlas gives.
    public var privateKey: Data?
    public var passphrase: String?
    public init(format: Format, certificate: Data, privateKey: Data? = nil, passphrase: String? = nil) {
        self.format = format
        self.certificate = certificate
        self.privateKey = privateKey
        self.passphrase = passphrase
    }
    public var description: String { "client certificate (\(format.rawValue))" }
}

/// A login of their own for agents (D13). When a connection has it, agents never use the other one, whatever is missing here.
public struct AgentCredentials: Codable, Sendable, Hashable, Redacted {
    /// `nil` for services that only take a token.
    public var username: String?
    /// Or a token.
    public var password: String?
    /// Instead of `password`.
    public var authentication: Authentication?
    public init(username: String? = nil, password: String? = nil, authentication: Authentication? = nil) {
        self.username = username
        self.password = password
        self.authentication = authentication
    }
    public var description: String { "credentials for agents" }
}

/// What one query can cost at most.
public struct QueryLimits: Codable, Sendable, Hashable {
    /// 1 GiB (BQ-3).
    public static let defaultBytesPerQuery: Int64 = 1 << 30
    /// BigQuery refuses a query that would read more. `nil` is the default, and never "no limit".
    public var bytesPerQuery: Int64?
    public init(bytesPerQuery: Int64? = nil) { self.bytesPerQuery = bytesPerQuery }
}

extension ConnectionConfig {
    /// BQ-3. Never less than zero, also when it comes from an edited vault.
    public var maximumBytesPerQuery: Int64 { max(0, limits?.bytesPerQuery ?? QueryLimits.defaultBytesPerQuery) }

    /// The connection with the login that a session of this kind has to use, and with no other one: what the drivers get.
    ///
    /// `SessionFactory` calls it for every session. Whoever opens a session for the user with the purpose of an agent, as dumps do, has to
    /// call it before with `.interactive`.
    public func forSession(_ purpose: SessionPurpose) -> ConnectionConfig {
        var config = self
        config.agentCredentials = nil
        if case .agent = purpose, let agentCredentials {
            // All of it: a mix of the two could log in as the user.
            (config.username, config.password) = (agentCredentials.username, agentCredentials.password)
            config.authentication = agentCredentials.authentication
            config.removeCertificateLogin()
        }
        return config
    }

    /// Where MongoDB looks the user up. Without `authSource` it is the database of the connection.
    public var authenticationDatabase: String {
        options.first { ConnectionParameters.normalized($0.key) == "authsource" && !$0.value.isEmpty }?.value ?? database.flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
    }

    /// In MongoDB a client certificate can be the whole login, whatever the user and the password are.
    private mutating func removeCertificateLogin() {
        func value(_ name: String) -> String? { options.first { ConnectionParameters.normalized($0.key) == name }?.value.lowercased() }
        guard engine == .mongodb, value("authmechanism") == "mongodb-x509" else { return }
        tls.clientIdentity = nil
        // The place where only certificates are. The users with a password are in `admin`, as every one of Atlas.
        let isExternal = value("authsource") == "$external"
        options = options.filter { ConnectionParameters.normalized($0.key) != "authmechanism" && !(isExternal && ConnectionParameters.normalized($0.key) == "authsource") }
        if isExternal { options["authSource"] = "admin" }
    }
}
