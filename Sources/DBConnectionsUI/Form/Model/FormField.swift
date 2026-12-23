/// What a login can have. The user and the agents have one each (D13).
enum LoginField: Hashable, CaseIterable {
    case username, password, token
    case profile, region, account
    case key, impersonatedAccount, quotaProject
}

/// Everything that can have a problem or take the focus.
enum FormField: Hashable {
    case connectionString
    case name
    case file, accountID, databaseID, project, dataset, location, billingProject
    case host, port
    case login(LoginField)
    case database, group
    case limit
    case tls, caCertificate, clientCertificate, passphrase, encryptionKey
    case sshHost, sshPort, sshUsername, sshIdentityFile
    case parameters
    case alias
    case agentLogin(LoginField)

    static let username = login(.username), password = login(.password), token = login(.token)

    /// In the order of the form.
    static let allCases: [FormField] = [.connectionString, .name, .file, .accountID, .databaseID, .project, .dataset, .location, .billingProject, .host, .port]
        + LoginField.allCases.map(login)
        + [.database, .group, .limit, .tls, .caCertificate, .clientCertificate, .passphrase, .encryptionKey]
        + [.sshHost, .sshPort, .sshUsername, .sshIdentityFile, .parameters, .alias] + LoginField.allCases.map(agentLogin)
}

/// Whose login a part of the form is about.
enum LoginOwner: Hashable {
    case user, agents

    func field(_ field: LoginField) -> FormField { self == .user ? .login(field) : .agentLogin(field) }
}
