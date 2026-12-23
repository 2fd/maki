import Foundation

/// Pieces of a connection string, whatever its format, on their way to a `ConnectionConfig`.
struct ConnectionDraft {
    let engine: Engine
    var scheme: ConnectionScheme?
    var hosts: [HostToken] = []
    var username: String?
    var password: String?
    var database: String?
    var parameters = ConnectionParameters([])
    var notes: [String] = []

    init(engine: Engine, scheme: ConnectionScheme? = nil) { self.engine = engine; self.scheme = scheme }

    mutating func readUserinfo(_ userinfo: Scalars) {
        let colon = userinfo.firstIndex(of: ":")
        var user = userinfo[..<(colon ?? userinfo.endIndex)]
        var secret = colon.map { userinfo[($0 + 1)...] } ?? []
        if engine == .redis, colon == nil {
            (user, secret) = ([], user)
            notes.append("The text before “@” was read as the password, as redis-cli does.")
        }
        username = PercentEncoding.decode(user).text
        guard !Self.isPlaceholder(secret) else {
            notes.append("The password is a placeholder. Type the real one.")
            return
        }
        let decoded = PercentEncoding.decode(secret)
        password = decoded.text
        let hasUnescapedCharacters = secret.contains { "@/?#[]".unicodeScalars.contains($0) }
        if decoded.isAmbiguous || (decoded.hasEscapes && hasUnescapedCharacters) {
            notes.append("The password mixes “%” escapes with unescaped characters. Check that it is right.")
        }
    }

    mutating func finish() throws -> ParsedConnection {
        takeAddressParameters()
        let host = try resolveHosts()
        takeCredentialParameters()
        takeDatabase()
        let tls = TLSParameters.take(from: &parameters, engine: engine, scheme: scheme, host: host[0], notes: &notes)
        let options = parameters.remaining
        if parameters.hasDuplicates { notes.append("Some parameters appear more than once. The last value of each is used.") }

        // Drivers send these inside NUL-terminated fields.
        let texts = [username, password, database, tls.caCertificatePath].compactMap(\.self) + options.keys + options.values
        guard !texts.contains(where: { $0.containsScalar("\0") }) else {
            throw DBError.syntax(message: "A value contains a zero byte (%00), which servers do not accept.", position: nil)
        }

        let (environment, environmentNote) = ConnectionSuggestions.environment(host: host[0], database: database)
        if let environmentNote { notes.append(environmentNote) }
        let name = ConnectionSuggestions.name(engine: engine, host: host[0], database: database, environment: environment)
        let config = ConnectionConfig(name: name, engine: engine, hosts: host, usesSRV: scheme?.usesSRV == true, username: username,
                                      password: password, database: database, tls: tls, options: options, environment: environment,
                                      alias: ConnectionAlias.slugify(name))
        return ParsedConnection(config: config, notes: notes)
    }

    // MARK: Hosts

    /// libpq accepts the address as parameters too: `postgres:///db?host=…&port=…`.
    private mutating func takeAddressParameters() {
        guard engine == .postgres else { return }
        let ports = parameters.take("port").map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) } ?? []
        if let names = parameters.take("host", "hostaddr") {
            hosts = names.split(separator: ",", omittingEmptySubsequences: false).map { HostToken(host: String($0)) }
        }
        guard !ports.isEmpty else { return }
        if hosts.isEmpty { hosts = [HostToken(host: "")] }
        for index in hosts.indices {
            // One port applies to every host. 0 fails validation later, with the right message.
            hosts[index].port = Int(ports.count == 1 ? ports[0] : index < ports.count ? ports[index] : "") ?? 0
        }
    }

    private mutating func resolveHosts() throws -> [HostPort] {
        var resolved: [HostPort] = []
        var usedLocalhost = false
        for token in hosts.isEmpty ? [HostToken(host: "")] : hosts {
            if token.isSocketPath { notes.append("Unix sockets are not supported. The host is set to localhost.") }
            let isMissing = token.host.isEmpty || token.isSocketPath
            if token.host.isEmpty { usedLocalhost = true }
            guard isMissing || HostList.isIPv6(token.host) || HostList.isValidName(token.host) else { throw HostList.Problem.host.error }
            let port = token.port ?? engine.defaultPort
            guard (1...65535).contains(port) else { throw HostList.Problem.port.error }
            resolved.append(HostPort(host: isMissing ? "localhost" : token.host, port: port))
        }
        if usedLocalhost { notes.append("The text has no host. It is set to localhost.") }
        if scheme?.usesSRV == true, hosts.contains(where: { $0.port != nil }) {
            notes.append("mongodb+srv takes the port from DNS. The port was ignored.")
        }
        guard engine != .mongodb || scheme?.usesSRV == true else { return resolved }
        if resolved.count > 1 { notes.append("Only the first host is used.") }
        if scheme?.usesSRV == true { resolved[0].port = engine.defaultPort }
        return [resolved[0]]
    }

    // MARK: Credentials and database

    private mutating func takeCredentialParameters() {
        if engine != .mongodb {
            username = parameters.take("user", "username") ?? username
            password = parameters.take("password") ?? password
        }
        if username?.isEmpty == true { username = nil }
        if password?.isEmpty == true { password = nil }
        if engine == .memcached, username != nil || password != nil {
            (username, password) = (nil, nil)
            notes.append("Memcached authentication is not supported. The user and password were ignored.")
        }
    }

    private mutating func takeDatabase() {
        switch engine {
        case .postgres: database = parameters.take("dbname") ?? database
        case .redis: database = parameters.take("db") ?? database
        case .mysql, .memcached, .mongodb: break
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

    /// `<password>` from Atlas, `[YOUR-PASSWORD]` from Supabase.
    private static func isPlaceholder(_ secret: Scalars) -> Bool {
        guard let first = secret.first, let last = secret.last, (first == "<" && last == ">") || (first == "[" && last == "]") else { return false }
        let words = String(secret.dropFirst().dropLast()).lowercased()
        return words.contains("password") && words.unicodeScalars.allSatisfy { $0.isASCIILetter || " _-".unicodeScalars.contains($0) }
    }
}
