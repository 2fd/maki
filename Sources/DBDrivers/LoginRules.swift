import DBCore

/// Refuses the logins that a driver would read in part. Going on would log in in another way than the one that the user chose, and nobody
/// would know.
enum LoginRules {
    /// - Parameter config: The whole connection, before `forSession`.
    static func check(_ config: ConnectionConfig, for purpose: SessionPurpose) throws(DBError) {
        if case .agent = purpose, let own = config.agentCredentials, !own.isEnough(for: config.serviceKind) {
            throw .authentication("Agents have a login of their own in this connection, and it is not complete. Complete it in the settings of the connection, or remove it.")
        }
        let config = config.forSession(purpose)
        if let authentication = config.authentication, !authentication.works(with: config.serviceKind) {
            throw .unsupported("This app cannot log in to \(config.serviceKind.displayName) with that kind of cloud account. Choose another login in the settings of the connection.")
        }
        guard config.tls.clientIdentity == nil || config.tls.mode != .disable else {
            throw .tls("The connection has a client certificate, which is only sent with TLS. Turn TLS on, or remove the certificate.")
        }
    }
}

private extension AgentCredentials {
    /// Whatever is missing here could be taken from something else of the user: the certificate of the connection, or a server that asks for
    /// nothing (D13).
    func isEnough(for kind: ServiceKind) -> Bool {
        let hasUser = username?.isEmpty == false, hasPassword = password?.isEmpty == false
        return switch kind {
        // They have no logins.
        case .sqlite, .memcached: true
        case .d1, .turso: hasPassword
        case .mongodb: hasUser && hasPassword
        case .bigquery: authentication != nil
        // A server can take a user without a password.
        case .postgres, .mysql: hasUser
        case .redis: hasUser || hasPassword
        }
    }
}

private extension Authentication {
    func works(with kind: ServiceKind) -> Bool {
        switch self {
        case .awsIAM, .googleIAM: kind == .postgres || kind == .mysql
        case .google: kind == .bigquery
        }
    }
}
