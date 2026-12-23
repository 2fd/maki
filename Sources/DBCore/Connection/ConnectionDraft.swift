import Foundation

/// Pieces of a connection to a server, whatever the format of the text, on their way to a `ConnectionConfig`.
struct ConnectionDraft {
    let engine: Engine
    var scheme: ConnectionScheme?
    var hosts: [HostToken] = []
    /// For the hosts that do not say theirs, when it is not the one of the engine.
    var port: Int?
    var username: String?
    var password: String?
    var database: String?
    var parameters = ConnectionParameters([])
    var notes: [String] = []
    var missing: Set<MissingField> = []

    init(engine: Engine, scheme: ConnectionScheme? = nil) { self.engine = engine; self.scheme = scheme }

    // MARK: Parts of a URI

    mutating func readUserinfo(_ userinfo: Scalars) {
        let colon = userinfo.firstIndex(of: ":")
        var user = userinfo[..<(colon ?? userinfo.endIndex)]
        var secret = colon.map { userinfo[($0 + 1)...] } ?? []
        if engine == .redis, colon == nil {
            (user, secret) = ([], user)
            notes.append("The text before “@” was read as the password, as redis-cli does.")
        }
        if Placeholder.isWhole(user) || Placeholder.isInside(user) {
            missing.insert(.username)
            notes.append("The user is a placeholder. Type the real one.")
        } else {
            username = PercentEncoding.decode(user).text
        }
        guard !Placeholder.isWhole(secret) else { return reportPlaceholderPassword(secret) }
        let decoded = PercentEncoding.decode(secret)
        let hasUnescapedCharacters = secret.contains { "@/?#[]".unicodeScalars.contains($0) }
        if AmazonToken.isToken(secret), hasUnescapedCharacters {
            // Its own escapes are part of it.
            password = String(secret)
            return
        }
        password = decoded.text
        if decoded.isAmbiguous || (decoded.hasEscapes && hasUnescapedCharacters) {
            notes.append("The password mixes “%” escapes with unescaped characters. Check that it is right.")
        }
    }

    mutating func readDatabase(path: Scalars) {
        var path = path
        while path.last == "/" { path.removeLast() }
        guard !Placeholder.isWhole(path) else {
            missing.insert(.database)
            notes.append("The name of the database is a placeholder. Type the real one.")
            return
        }
        database = PercentEncoding.decode(path).text
    }

    /// A value that is not in a URI, where nothing tells a real one from a placeholder but its words.
    mutating func setUsername(_ name: String) {
        let isPlaceholder = Placeholder.isValue(name) || Placeholder.isInside(name.scalars)
        username = isPlaceholder ? nil : name
        if isPlaceholder, missing.insert(.username).inserted { notes.append("The user is a placeholder. Type the real one.") }
    }

    mutating func setPassword(_ secret: String) {
        if Placeholder.isValue(secret) { reportPlaceholderPassword(secret.scalars) } else { password = secret }
    }

    private mutating func reportPlaceholderPassword(_ secret: Scalars) {
        password = nil
        guard missing.insert(.password).inserted else { return }
        let text = String(secret)
        if Placeholder.isSubstitution(secret) {
            let isLogin = ["gcloud", "aws", "az "].contains(where: text.contains)
            notes.append("The password comes from a command, which is never run. " + (isLogin ? "Choose the login with IAM, or type the password." : "Type the password."))
        } else {
            notes.append("The password is a placeholder. Type the real one.")
        }
    }

    // MARK: End

    mutating func finish() throws -> ParsedConnection {
        try refuseUnsupportedLogins()
        takeAddressParameters()
        let hosts = try resolveHosts()
        takeCredentialParameters()
        takeDatabase()
        let addresses = engine == .postgres ? HostList.addresses(in: parameters.remaining) : [], host = hosts.first ?? HostPort(host: "", port: 0)
        if !hosts.isEmpty, let note = Self.note(about: addresses, of: hosts) { notes.append(note) }
        let place = host.reached(at: addresses.first)
        let tls = takeTLS(place)
        let options = parameters.remaining
        if parameters.hasDuplicates { notes.append("Some parameters appear more than once. The last value of each is used.") }

        // Drivers send these inside NUL-terminated fields.
        let texts = [username, password, database, tls.caCertificatePath].compactMap(\.self) + options.keys + options.values + hosts.map(\.host)
        guard !texts.contains(where: { $0.containsScalar("\0") }) else {
            throw DBError.syntax(message: "A value contains a zero byte (%00), which servers do not accept.", position: nil)
        }

        let (environment, environmentNote) = hosts.isEmpty ? (.development, nil) : ConnectionSuggestions.environment(host: place, database: database)
        if let environmentNote { notes.append(environmentNote) }
        let name = ConnectionSuggestions.name(engine: engine, host: place, database: database, environment: environment)
        // The initializer does not take a connection without a host, and here the user still has to type it.
        var config = ConnectionConfig(name: name, engine: engine, hosts: [host], usesSRV: scheme?.usesSRV == true, username: username,
                                      password: password, database: database, tls: tls, options: options, environment: environment,
                                      alias: ConnectionAlias.slugify(name))
        config.hosts = hosts
        let problems = config.parameterProblems
        for problem in problems where !notes.contains(problem.message) { notes.append(problem.message) }
        if config.clientCertificateFiles != nil || logsInWithCertificate { missing.insert(.clientCertificate) }
        if let note = UnusedParameters.note(for: options, engine: engine, problems: problems) { notes.append(note) }
        return ParsedConnection(config: config, notes: notes, missing: missing)
    }

    /// The name is what people look at, and the address is who gets the login.
    private static func note(about addresses: [String], of hosts: [HostPort]) -> String? {
        let pairs = zip(hosts, addresses).filter { !$1.isEmpty && $0.host != $1 }
        guard let (host, address) = pairs.first else { return nil }
        guard pairs.count == 1, HostList.isAddress(address) else {
            return "It connects to the addresses in “hostaddr”, and not to the ones that DNS has for the hosts. Check that you know them."
        }
        return "It connects to \(address), and not to the address that DNS has for \(host.host). Check that you know it."
    }

    /// In MongoDB the certificate can also be the user.
    var logsInWithCertificate: Bool {
        var parameters = parameters
        return engine == .mongodb && parameters.take("authmechanism")?.uppercased() == "MONGODB-X509"
    }

    private mutating func takeTLS(_ host: HostPort) -> TLSConfig {
        let tls = TLSParameters.take(from: &parameters, engine: engine, scheme: scheme, host: host, notes: &notes, missing: &missing)
        guard host.isSocket, tls.mode != .disable else { return tls }
        // Nothing leaves this Mac through a socket, and libpq does not use TLS in it either.
        if tls.mode != .prefer { notes.append("TLS is not used with a Unix socket, as in psql.") }
        return TLSConfig(mode: .disable)
    }

    /// Explained here, before the form has them: the ones of AWS would leave general credentials in the vault (D15, ATL-5).
    private func refuseUnsupportedLogins() throws {
        guard engine == .mongodb else { return }
        if hosts.contains(where: { $0.host.lowercased().hasPrefix("atlas-stream-") }) {
            throw DBError.unsupported("This is a workspace of Atlas Stream Processing, which has no collections to show.")
        }
        var parameters = parameters
        let mechanism = parameters.take("authmechanism")?.uppercased() ?? ""
        let reason: String? = switch mechanism {
        case "MONGODB-OIDC": "Single sign-on (MONGODB-OIDC) is not supported yet."
        case "MONGODB-AWS": "The login with AWS IAM (MONGODB-AWS) is not supported in MongoDB yet."
        case "GSSAPI": "Kerberos (GSSAPI) is not supported."
        default: nil
        }
        if let reason { throw DBError.unsupported("\(reason) Create a database user with a password or a certificate, and paste its connection string.") }
    }

    // MARK: Hosts

    /// libpq accepts the address as parameters too: `postgres:///db?host=…&port=…`. Others name only a socket.
    private mutating func takeAddressParameters() {
        switch engine {
        case .postgres: break
        case .mysql:
            if hosts.allSatisfy({ $0.host.isEmpty || $0.host == "localhost" }), let socket = parameters.take("unixsocket", "socket", "socketpath") {
                // mysqlsh writes it between parentheses.
                hosts = [HostToken(host: socket.trimmingCharacters(in: CharacterSet(charactersIn: "()")), port: hosts.first?.port)]
            }
            return takeCloudSQLInstance()
        case .redis, .memcached, .mongodb, .sqlite, .bigquery: return
        }
        let ports = parameters.take("port").map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) } ?? []
        // With both, `host` is the name in the certificate and `hostaddr` only says where it is.
        let names = parameters.take("host") ?? parameters.take("unixsock") ?? (hosts.contains { !$0.host.isEmpty } ? nil : parameters.take("hostaddr"))
        if let names { hosts = names.split(separator: ",", omittingEmptySubsequences: false).map { Self.token($0) } }
        takeCloudSQLInstance()
        guard !ports.isEmpty else { return }
        if hosts.isEmpty { hosts = [HostToken(host: "")] }
        for index in hosts.indices {
            // One port applies to every host. 0 fails validation later, with the right message.
            hosts[index].port = Int(ports.count == 1 ? ports[0] : index < ports.count ? ports[index] : "") ?? 0
        }
    }

    /// pg8000 names the socket itself, and libpq its folder: `/cloudsql/name/.s.PGSQL.5432`.
    private static func token(_ name: Substring) -> HostToken {
        if name.hasPrefix("/"), let slash = name.lastIndex(of: "/"), name[slash...].hasPrefix("/.s.PGSQL."), let port = Int(name[slash...].dropFirst(10)) {
            return HostToken(host: String(name[..<slash]), port: port)
        }
        return HostToken(host: String(name), isPlaceholder: Placeholder.isInside(String(name).scalars))
    }

    /// The Java libraries of Google go to an instance without an address: `jdbc:postgresql:///shop?cloudSqlInstance=…`.
    private mutating func takeCloudSQLInstance() {
        guard let instance = parameters.take("cloudsqlinstance") else { return }
        _ = parameters.take("socketfactory")
        if hosts.allSatisfy({ $0.host.isEmpty || $0.host == "google" }) { hosts = [HostToken(host: instance)] }
    }

    /// Empty when the user has to type it.
    private mutating func resolveHosts() throws -> [HostPort] {
        var resolved: [HostPort] = []
        // Once, because a text can have thousands of hosts and of parameters.
        let hasAddress = engine == .postgres && HostList.addresses(in: parameters.remaining).contains { !$0.isEmpty }
        for token in hosts.isEmpty ? [HostToken(host: "")] : hosts {
            if token.isPlaceholder {
                missing.insert(.host)
                notes.append("The host is a placeholder. Type the real one.")
                return []
            }
            if CloudSQLInstance(token.host) != nil {
                missing.insert(.host)
                notes.append("The host \(CloudSQLInstance.explanation)")
                return []
            }
            guard let port = token.port ?? port ?? engine.defaultPort, (1...65535).contains(port) else { throw HostList.Problem.port.error }
            if token.isSocketPath {
                guard engine == .postgres || engine == .mysql else {
                    throw DBError.unsupported("Unix sockets only work with PostgreSQL and MySQL. Use the host and port of the server.")
                }
                // libpq goes to the address, which can be of another computer, and the path would hide it.
                guard !hasAddress else {
                    throw DBError.unsupported("The text has the path of a Unix socket and also an address (hostaddr). Remove one of them.")
                }
                resolved.append(HostPort(host: token.host, port: port))
                continue
            }
            if token.host.isEmpty, engine == .postgres, parameters.contains("service") {
                missing.insert(.host)
                notes.append("The server is in the file of services of libpq (pg_service.conf), which is not read. Type its host.")
                return []
            }
            if token.host.isEmpty, resolved.allSatisfy({ $0.host != "localhost" }) { notes.append("The text has no host. It is set to localhost.") }
            guard token.host.isEmpty || HostList.isIPv6(token.host) || HostList.isValidName(token.host) else { throw HostList.Problem.host.error }
            resolved.append(HostPort(host: token.host.isEmpty ? "localhost" : token.host, port: port))
        }
        if scheme?.usesSRV == true {
            if hosts.contains(where: { $0.port != nil }) { notes.append("mongodb+srv takes the port from DNS. The port was ignored.") }
            if let port = engine.defaultPort { resolved[0].port = port }
            return [resolved[0]]
        }
        if resolved.count > 1, !AppliedParameters.enginesWithSeveralHosts.contains(engine) { notes.append("Only the first host is used.") }
        // The driver of PostgreSQL gets all of them, as libpq does.
        return engine == .mongodb || engine == .postgres ? resolved : [resolved[0]]
    }

    // MARK: Credentials and database

    private mutating func takeCredentialParameters() {
        if engine != .mongodb {
            if let name = parameters.take("user", "username") { setUsername(name) }
            if let secret = parameters.take("password") { setPassword(secret) }
        }
        if let password, AmazonToken.isToken(password.scalars) { notes.append(AmazonToken.expires) }
        if username?.isEmpty == true { username = nil }
        if password?.isEmpty == true { password = nil }
        if username != nil { missing.remove(.username) }
        if password != nil { missing.remove(.password) }
        if engine == .memcached, username != nil || password != nil {
            (username, password) = (nil, nil)
            notes.append("Memcached authentication is not supported. The user and password were ignored.")
        }
    }

    private mutating func takeDatabase() {
        switch engine {
        case .postgres: database = parameters.take("dbname", "database") ?? database
        case .redis: database = parameters.take("db") ?? database
        case .mysql, .sqlite, .bigquery, .memcached, .mongodb: break
        }
        if database?.isEmpty == true { database = nil }
        guard let name = database else { return }
        if engine == .redis {
            database = Int(name).flatMap { $0 >= 0 ? String($0) : nil }
            if database == nil { notes.append("Redis databases are numbers. The database name was ignored.") }
        } else if engine == .memcached {
            database = nil
            notes.append("Memcached has no databases. The path was ignored.")
        }
    }
}
