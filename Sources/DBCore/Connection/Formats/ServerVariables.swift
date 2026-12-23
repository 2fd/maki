import Foundation

/// A server in several variables or settings: `PGHOST` and `PGUSER`, `DB_HOST` and `DB_USERNAME`, or the `host`, `port` and `user` that the
/// panels list one under the other.
enum ServerVariables {
    /// The variables of libpq and the settings that they stand for, without `PGHOST` and `PGPASSWORD`.
    static let libpq: [(name: String, key: String)] = [
        ("PGHOSTADDR", "hostaddr"), ("PGPORT", "port"), ("PGUSER", "user"), ("PGDATABASE", "database"), ("PGSSLMODE", "sslmode"), ("PGSSLROOTCERT", "sslrootcert"),
        ("PGSSLCERT", "sslcert"), ("PGSSLKEY", "sslkey"), ("PGSSLNEGOTIATION", "sslnegotiation"), ("PGCHANNELBINDING", "channel_binding"),
        ("PGTARGETSESSIONATTRS", "target_session_attrs"), ("PGOPTIONS", "options"), ("PGREQUIREAUTH", "require_auth"), ("PGREQUIREPEER", "requirepeer"),
        ("PGGSSENCMODE", "gssencmode"), ("PGSSLCRL", "sslcrl"), ("PGSSLCRLDIR", "sslcrldir"), ("PGSSLMINPROTOCOLVERSION", "ssl_min_protocol_version"),
        ("PGCONNECT_TIMEOUT", "connect_timeout"), ("PGAPPNAME", "application_name"), ("PGSERVICE", "service"),
    ]

    private static let hostNames = ["HOST", "HOSTNAME", "SERVER", "ENDPOINT"]
    private static let userNames = ["USER", "USERNAME"], passwordNames = ["PASSWORD", "PASS", "PWD"]
    private static let databaseNames = ["DATABASE", "NAME", "DB", "DBNAME", "DATABASE_NAME"], portNames = ["PORT", "TCP_PORT"]
    private static let modeNames = ["SSLMODE", "SSL_MODE", "SSL", "TLS"]
    private static let engineNames = ["CONNECTION", "ENGINE", "DRIVER", "TYPE", "DIALECT", "CLIENT", "SCHEME"]

    /// Everything comes from variables with the same start, so that the password of one server never goes to another.
    static func read(_ text: PastedText) throws -> ParsedConnection? {
        let variables = text.variables.uppercased()
        for name in variables.names {
            if let start = start(of: name, ending: ["DATABASE", "DB_DATABASE"]), variables[start + "CONNECTION"]?.lowercased().contains("sqlite") == true,
               variables[start + "HOST"] == nil, let path = variables[name] { return try SQLiteAddress.connection(to: path) }
            guard let start = start(of: name, ending: hostNames), let host = variables[name], let engine = engine(start: start, variables) else { continue }
            if let parsed = try connection(host, in: name, engine, start: start, variables) { return parsed }
        }
        return nil
    }

    private static func start(of name: String, ending names: [String]) -> String? {
        if name == "PGHOST" { return names.contains("HOST") ? "PG" : nil }
        guard let ending = names.first(where: { name == $0 || name.hasSuffix("_" + $0) }) else { return nil }
        return String(name.dropLast(ending.count))
    }

    /// `.some(nil)` when the text does not tell it, and `nil` for the variables of something else, such as `SMTP_HOST`.
    private static func engine(start: String, _ variables: PastedVariables) -> Engine?? {
        let words = Set(start.split(separator: "_").map(String.init))
        if let engine = engine(named: start) { return .some(engine) }
        guard words.isEmpty || !words.isDisjoint(with: ["DB", "DATABASE"]) else { return nil }
        for name in engineNames { if let value = variables[start + name], let engine = engine(named: value.uppercased()) { return .some(engine) } }
        return .some(nil)
    }

    private static func engine(named text: String) -> Engine? {
        let names: [(String, Engine)] = [("POSTGRES", .postgres), ("PGSQL", .postgres), ("MYSQL", .mysql), ("MARIADB", .mysql), ("REDIS", .redis), ("VALKEY", .redis), ("MEMCACHE", .memcached)]
        return text == "PG" ? .postgres : names.first { text.contains($0.0) }?.1
    }

    private static func connection(_ host: String, in name: String, _ engine: Engine?, start: String, _ variables: PastedVariables) throws -> ParsedConnection? {
        func value(_ names: [String]) -> String? { names.lazy.compactMap { variables[start + $0] }.first }
        let port = value(portNames), user = value(userNames), database = value(databaseNames)
        let secret = passwordNames.map { start + $0 }.first { variables[$0] != nil }, password = secret.flatMap { variables[$0] }
        // A list without names of its own needs more than a host to be a connection.
        guard [port, user, password, database].count(where: { $0 != nil }) >= (start.isEmpty ? 2 : 1) else { return nil }

        let tokens: [HostToken]
        do { tokens = try HostList.parse(host.scalars) } catch { if start.isEmpty { return nil } else { throw error.error } }
        let isPlanetScale = host.lowercased().hasSuffix(".connect.psdb.cloud")
        let known = engine ?? (isPlanetScale ? .mysql : Engine.allCases.first { $0.defaultPort != nil && $0.defaultPort == (port.flatMap { Int($0) } ?? tokens.first?.port) })
        var draft = ConnectionDraft(engine: known ?? .postgres)
        if known == nil { draft.notes.append("The text does not tell the engine. It is set to PostgreSQL.") }
        draft.hosts = tokens
        var settings = [("port", port), ("user", user), ("database", database), ("sslmode", value(modeNames))].compactMap { key, value in value.map { (key: key, value: $0) } }
        if start == "PG" { settings += libpq.compactMap { name, key in variables[name].map { (key, $0) } } }
        // The variable of Laravel. PHP checks the name in the certificate too.
        if draft.engine == .mysql, let authority = variables["MYSQL_ATTR_SSL_CA"] { settings += [("ssl-ca", authority), ("ssl-mode", "VERIFY_IDENTITY")] }
        try draft.complete(settings)
        if let secret, !variables.isSet(secret, for: name) {
            draft.missing.insert(.password)
            draft.notes.append("The text has several servers, and the password is of another one, so it was not used. Type the one of this server.")
        } else if let password {
            draft.setPassword(password)
        }
        return try draft.finish()
    }
}
