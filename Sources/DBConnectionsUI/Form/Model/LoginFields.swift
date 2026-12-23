import DBCore
import Foundation

/// How somebody logs in to a service, as typed. It keeps what other ways to log in had, so that trying one loses nothing.
struct LoginFields: Hashable, Redacted {
    enum Method: Hashable {
        /// A user and a password, or a token.
        case password
        case awsIAM, googleIAM
        case gcloud, serviceAccountKey
    }

    /// The one to use is `method(for:)`: this one may be of another service.
    var method = Method.password
    var username = ""
    var password = ""
    /// One for each service. The token of Cloudflare opens every database of the account, so a look at Turso must not send it there.
    private var tokens: [ServiceKind: String] = [:]
    /// Of the CLI `aws`. Empty for its defaults, as the account of `gcloud` is.
    var profile = "", region = ""
    var account = ""
    var key: ServiceAccountKey?
    var impersonates = false
    var impersonatedAccount = ""
    var quotaProject = ""
    /// Few people need it, so the form shows it only when the connection or the text already has one.
    private(set) var hasQuotaProject = false

    var description: String { "login" }

    subscript(tokenOf kind: ServiceKind) -> String {
        get { tokens[kind] ?? "" }
        // Without empty ones, so that two logins with the same tokens are equal.
        set { tokens[kind] = nonEmpty(newValue) }
    }

    init() {}

    /// The login of the user of a connection, or the one of its agents.
    init(username: String?, password: String?, authentication: Authentication?, for kind: ServiceKind) {
        self.username = username ?? ""
        if kind.usesToken { self[tokenOf: kind] = password ?? "" } else { self.password = password ?? "" }
        switch authentication {
        case .awsIAM(let identity): (method, profile, region) = (.awsIAM, identity.profile ?? "", identity.region ?? "")
        case .googleIAM(let identity): (method, account) = (.googleIAM, identity.account ?? "")
        case .google(let credentials):
            if case .serviceAccount(let key) = credentials.source { (method, self.key) = (.serviceAccountKey, key) } else { method = .gcloud }
            impersonates = credentials.impersonatedAccount != nil
            (impersonatedAccount, quotaProject) = (credentials.impersonatedAccount ?? "", credentials.quotaProject ?? "")
            hasQuotaProject = credentials.quotaProject != nil
        // The text that it came from asks for a key that only the user has.
        case nil: method = kind == .bigquery ? .serviceAccountKey : .password
        }
    }

    static func methods(for kind: ServiceKind) -> [Method] {
        switch kind {
        case .postgres, .mysql: [.password, .awsIAM, .googleIAM]
        case .bigquery: [.gcloud, .serviceAccountKey]
        case .sqlite, .d1, .turso, .redis, .memcached, .mongodb: [.password]
        }
    }

    func method(for kind: ServiceKind) -> Method {
        let methods = Self.methods(for: kind)
        return methods.contains(method) ? method : methods[0]
    }

    func usesIAM(for kind: ServiceKind) -> Bool { [.awsIAM, .googleIAM].contains(method(for: kind)) }

    // MARK: Reading

    /// What a connection stores. Whatever belongs to another way to log in stays out.
    func credentials(for kind: ServiceKind) -> AgentCredentials {
        let user = kind.hasUsers ? nonEmpty(username) : nil
        switch method(for: kind) {
        case .password: return AgentCredentials(username: user, password: !kind.hasLogin ? nil : nonEmpty(kind.usesToken ? trimmed(self[tokenOf: kind]) : password))
        case .awsIAM:
            return AgentCredentials(username: user, authentication: .awsIAM(AWSIdentity(profile: nonEmpty(trimmed(profile)), region: nonEmpty(trimmed(region)))))
        case .googleIAM: return AgentCredentials(username: user, authentication: .googleIAM(GoogleIdentity(account: nonEmpty(trimmed(account)))))
        case .gcloud: return AgentCredentials(authentication: .google(google(.authorizedUser, quotaProject: nonEmpty(trimmed(quotaProject)))))
        case .serviceAccountKey: return AgentCredentials(authentication: key.map { .google(google(.serviceAccount($0), quotaProject: nil)) })
        }
    }

    private func google(_ source: GoogleCredentials.Source, quotaProject: String?) -> GoogleCredentials {
        GoogleCredentials(source: source, impersonatedAccount: impersonates ? nonEmpty(trimmed(impersonatedAccount)) : nil, quotaProject: quotaProject)
    }

    /// - Parameter isRequired: an empty login is a mistake too. Many servers let the user in without a password.
    func problems(for kind: ServiceKind, isRequired: Bool) -> [LoginField: String] {
        guard kind.hasLogin else { return [:] }
        var problems: [LoginField: String] = [:]
        if kind.hasUsers, let problem = Self.zeroByte(in: username) { problems[.username] = problem }
        switch method(for: kind) {
        case .password where kind.usesToken: problems[.token] = problemOfToken(for: kind, isRequired: isRequired)
        case .password:
            if let problem = Self.zeroByte(in: password) { problems[.password] = problem }
            // The default user of Redis has no name.
            if isRequired, kind == .redis ? username.isEmpty && password.isEmpty : username.isEmpty { problems[.username] = "Type the user." }
        case .awsIAM, .googleIAM:
            if username.isEmpty { problems[.username] = "Type the user of the database that logs in with IAM." }
            let names: [(LoginField, String)] = method == .awsIAM ? [(.profile, profile), (.region, region)] : [(.account, account)]
            for (field, text) in names where !Self.isPlainName(trimmed(text)) { problems[field] = "Use only the name, without spaces." }
        case .serviceAccountKey where key == nil: problems[.key] = "Choose the key file of a service account."
        case .gcloud, .serviceAccountKey: problems = googleProblems
        }
        return problems
    }

    /// The parser owns the rules for tokens. Its messages never repeat them.
    private func problemOfToken(for kind: ServiceKind, isRequired: Bool) -> String? {
        let token = trimmed(self[tokenOf: kind])
        guard !token.isEmpty else { return isRequired ? "Type the token." : nil }
        let database = D1Database(accountID: String(repeating: "0", count: 32), databaseID: "00000000-0000-4000-8000-000000000000")
        let example = kind == .d1 ? ConnectionConfig(service: .d1(database), password: token)
            : ConnectionConfig(service: .libSQL, hosts: [HostPort(host: "example.turso.io", port: 443)], password: token)
        do {
            return try example.readBack().missing.contains(.password) ? "This is not a real token. Type yours." : nil
        } catch {
            return error.localizedDescription
        }
    }

    private var googleProblems: [LoginField: String] {
        var problems: [LoginField: String] = [:]
        let account = trimmed(impersonatedAccount), quota = trimmed(quotaProject)
        if impersonates, account.isEmpty {
            problems[.impersonatedAccount] = "Type the email of the service account."
        } else if impersonates, (try? example(impersonating: account, quota: nil).readBack()) == nil {
            problems[.impersonatedAccount] = "Use the email of a service account, such as reader@project.iam.gserviceaccount.com."
        }
        if method == .gcloud, !quota.isEmpty, (try? example(impersonating: nil, quota: quota).readBack())?.config.authentication != example(impersonating: nil, quota: quota).authentication {
            problems[.quotaProject] = "Use the ID of the project: letters, digits and dashes."
        }
        return problems
    }

    private func example(impersonating account: String?, quota: String?) -> ConnectionConfig {
        ConnectionConfig(service: .bigQuery(BigQueryProject(project: "example")),
                         authentication: .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: account, quotaProject: quota)))
    }

    static func zeroByte(in text: String) -> String? {
        text.unicodeScalars.contains("\0") ? "This has a zero byte, which servers do not accept. Type it again." : nil
    }

    /// It becomes a part of an argument of a CLI, which checks it again.
    private static func isPlainName(_ text: String) -> Bool {
        text.utf8.count <= 256 && !text.contains("://") && !text.unicodeScalars.contains { $0.properties.isWhitespace || $0.properties.generalCategory == .control }
    }
}

extension ServiceKind {
    /// SQLite files and Memcached let everybody in.
    var hasLogin: Bool { self != .sqlite && self != .memcached }
    var usesToken: Bool { self == .d1 || self == .turso }
    var hasUsers: Bool { hasLogin && !usesToken && self != .bigquery }
    /// What a connection string of this service leaves out when it is copied without secrets.
    var secretName: String { usesToken ? "token" : self == .bigquery ? "key" : "password" }
}

extension ConnectionConfig {
    /// A connection to nowhere in particular, to check one value with the rules of the parser.
    init(service: ConnectionService, hosts: [HostPort] = [], password: String? = nil, authentication: Authentication? = nil) {
        self.init(name: "", engine: service.engine, hosts: [HostPort(host: "", port: 0)], password: password, tls: TLSConfig(mode: service.hasHost ? .verifyFull : .disable),
                  service: service, authentication: authentication)
        self.hosts = hosts
    }

    func readBack() throws -> ParsedConnection {
        try ConnectionStringParser.parse(ConnectionStringFormatter.string(from: self, includePassword: true))
    }
}

func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }
