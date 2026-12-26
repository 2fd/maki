import DBCore
import Foundation

/// The form as the user types it. What is left empty gets a value guessed from the rest.
struct ConnectionFields: Hashable {
    var name = ""
    var server = ServerFields()
    /// `nil` until the user picks one: it follows the host, so that a production server is not taken for a local one.
    var environment: ConnectionEnvironment?
    var color = ConnectionColor.gray
    var group = ""
    var alias = ""
    var agentAccess = AgentAccess.readOnly
    /// The one that the approval window suggests (APR-9).
    var approvalDuration = ApprovalDuration.once
    /// `nil` until the user picks one: it follows the environment.
    var safeMode: SafeMode?
    /// Of BigQuery.
    var limit = LimitFields()
    /// Agents log in with `agentLogin` and never as the user (D13).
    var hasAgentLogin = false
    var agentLogin = LoginFields()

    init() {}

    init(_ config: ConnectionConfig) {
        name = config.name
        server = ServerFields(config)
        environment = config.environment
        color = config.color
        group = config.group ?? ""
        alias = config.alias
        agentAccess = config.agentAccess
        approvalDuration = config.suggestedDuration
        safeMode = config.safeMode
        limit = LimitFields(config.limits)
        if let login = config.agentCredentials {
            hasAgentLogin = true
            agentLogin = LoginFields(username: login.username, password: login.password, authentication: login.authentication, for: server.kind)
        }
    }

    /// Name and environment that the place of the database suggests.
    var suggestion: (name: String, environment: ConnectionEnvironment)? {
        guard let hosts = server.hosts else { return nil }
        var config = ConnectionConfig(name: "", engine: server.kind.engine, hosts: [HostPort(host: "", port: 0)], usesSRV: server.usesSRV,
                                      database: server.hasDatabase ? String(server.database.prefix(200)) : nil, service: server.service)
        config.hosts = hosts
        if !server.hostAddresses.isEmpty { config.options = ["hostaddr": server.hostAddresses.joined(separator: ",")] }
        guard config.problem == nil else { return nil }
        let text = ConnectionStringFormatter.string(from: config, includePassword: false)
        return (try? ConnectionStringParser.parse(text)).map { ($0.config.name, $0.config.environment) }
    }

    var effectiveName: String { nonEmpty(trimmed(name)) ?? suggestion?.name ?? server.kind.displayName }
    var effectiveEnvironment: ConnectionEnvironment { environment ?? suggestion?.environment ?? (server.kind == .sqlite ? .local : .development) }

    /// Production starts with a question before each write (QRY-5).
    var effectiveSafeMode: SafeMode { safeMode ?? (effectiveEnvironment == .production ? .confirmWrites : .off) }

    /// The alias that will be saved. `aliases` are those of the other connections.
    func effectiveAlias(among aliases: [String]) -> String {
        nonEmpty(trimmed(alias)) ?? ConnectionAlias.unique(ConnectionAlias.slugify(effectiveName), among: aliases)
    }

    /// What agents log in with. `nil` when it is as the user does.
    var agentCredentials: AgentCredentials? {
        hasAgentLogin && server.kind.hasLogin ? agentLogin.credentials(for: server.kind) : nil
    }

    func problems(among aliases: [String]) -> [FormField: String] {
        var problems = server.problems
        problems[.alias] = ConnectionAlias.problem(with: effectiveAlias(among: aliases), among: aliases)
        if server.kind == .bigquery { problems[.limit] = limit.problem }
        problems.merge(problemsOfAgentLogin) { first, _ in first }
        return problems
    }

    private var problemsOfAgentLogin: [FormField: String] {
        guard let agentCredentials else { return [:] }
        let kind = server.kind
        var problems: [FormField: String] = [:]
        for (field, problem) in agentLogin.problems(for: kind, isRequired: true) { problems[.agentLogin(field)] = problem }
        guard problems.isEmpty else { return problems }
        let first = FormField.agentLogin(LoginFields.fields(of: agentLogin.method(for: kind), for: kind)[0])
        if agentCredentials == server.login.credentials(for: kind) {
            problems[first] = "This is how you log in too, so it does not limit agents. Use another one, or turn this off."
        } else if agentLogin.usesIAM(for: kind), let problem = server.problemOfIAM(agentLogin) {
            problems[first] = problem
        } else if let problem = server.problemOfClearText {
            problems[first] = problem
        }
        return problems
    }

    /// `nil` when there are problems.
    func config(id: UUID, among aliases: [String]) -> ConnectionConfig? {
        guard problems(among: aliases).isEmpty else { return nil }
        let settings = ConnectionConfig(id: id, name: effectiveName, engine: server.kind.engine, hosts: [HostPort(host: "", port: 0)],
                                        environment: effectiveEnvironment, color: color, group: nonEmpty(trimmed(group)),
                                        alias: effectiveAlias(among: aliases), agentAccess: agentAccess, safeMode: effectiveSafeMode,
                                        agentCredentials: agentCredentials, limits: limit.limits, approvalDuration: approvalDuration == .once ? nil : approvalDuration)
        return server.apply(to: settings)
    }

    // MARK: Changing it

    /// Going to production turns on the safe mode if it was off. The user can turn it off again after that.
    mutating func choose(_ new: ConnectionEnvironment) {
        if new == .production, effectiveEnvironment != .production, safeMode == .off { safeMode = .confirmWrites }
        environment = new
    }

    /// What a test tried. Another name or colour does not make its result old.
    struct Tested: Hashable {
        var server: ServerFields
        var agentLogin: LoginFields?
        var hasAgents: Bool
    }

    var tested: Tested { Tested(server: server, agentLogin: hasAgentLogin ? agentLogin : nil, hasAgents: agentAccess != .off) }

    /// Takes the place and the login of a connection string, and keeps what the user decided.
    ///
    /// - Returns: false if the login of agents was removed, because it was for another server and this one must not get it.
    @discardableResult
    mutating func take(_ config: ConnectionConfig) -> Bool {
        let old = server
        server = ServerFields(config)
        server.complete(with: old)
        if let limits = config.limits { limit = LimitFields(limits) }
        guard hasAgentLogin, !server.isSamePlace(as: old) else { return true }
        (hasAgentLogin, agentLogin) = (false, LoginFields())
        return false
    }
}

extension LoginFields {
    /// What each way to log in asks for, in order.
    static func fields(of method: Method, for kind: ServiceKind) -> [LoginField] {
        switch method {
        case .password: kind.usesToken ? [.token] : [.username, .password]
        case .awsIAM: [.username, .profile, .region]
        case .googleIAM: [.username, .account]
        case .gcloud: [.quotaProject, .impersonatedAccount]
        case .serviceAccountKey: [.key, .impersonatedAccount]
        }
    }
}

extension ServerFields {
    func isSamePlace(as other: ServerFields) -> Bool {
        (kind, usesSRV, isSocket) == (other.kind, other.usesSRV, other.isSocket) && service == other.service && goesToTheSameServers(as: other)
    }

    /// The addresses too: with one, the name of the host is only what people read.
    private func goesToTheSameServers(as other: ServerFields) -> Bool { hosts == other.hosts && hostAddresses == other.hostAddresses }

    /// Fills in what the text of a connection string could not have, or did not have. A secret never goes to another server than before.
    fileprivate mutating func complete(with old: ServerFields) {
        if kind.engine.hasServers {
            usesSSH = old.usesSSH
            sshHost = old.sshHost
            sshPort = old.sshPort
            sshUsername = old.sshUsername
            sshIdentityFile = old.sshIdentityFile
        }
        guard kind == old.kind else { return }
        switch kind {
        // The panels give the IDs and the token in different places, so they are pasted one by one. They all go to the same server.
        case .d1:
            if d1.accountID.isEmpty { d1.accountID = old.d1.accountID }
            if d1.databaseID.isEmpty { d1.databaseID = old.d1.databaseID }
            if login[tokenOf: .d1].isEmpty { login[tokenOf: .d1] = old.login[tokenOf: .d1] }
        case .bigquery:
            if bigQuery.project.isEmpty { bigQuery = old.bigQuery }
            if login.key == nil, login.method == .serviceAccountKey { login = old.login }
        case .turso:
            if host.isEmpty { (host, port, tlsMode) = (old.host, old.port, old.tlsMode) }
        case .postgres, .mysql, .redis, .mongodb:
            if certificate.isEmpty, goesToTheSameServers(as: old) { certificate = old.certificate }
        case .sqlite, .memcached: break
        }
    }
}
