import Foundation

/// Writes a connection as a URI (CON-7). `ConnectionStringParser` reads it back to the same connection, except for what a
/// URI cannot carry: the SSH tunnel, certificates of the client, logins with a CLI, and the settings of this app (name, color, access, …).
///
/// A file is a URI of SQLite and BigQuery has the form of SQLAlchemy, with a few parameters that only this app knows. D1 has no form that
/// everybody accepts: this one is the one of the most tools.
public enum ConnectionStringFormatter {
    /// Without the password, options that look like secrets are left out too.
    public static func string(from config: ConnectionConfig, includePassword: Bool) -> String {
        switch config.endpoint {
        case .servers(let hosts, let usesSRV):
            hosts.first.map { serverURI(of: config, hosts, primary: $0, usesSRV: usesSRV, includePassword: includePassword) } ?? ""
        case .file(let file): fileURI(file)
        case .d1(let database): d1URI(database, token: includePassword ? config.password : nil)
        case .libSQL(let host): libSQLURI(of: config, host, includePassword: includePassword)
        case .bigQuery(let project): bigQueryURI(of: config, project, includePassword: includePassword)
        }
    }

    // MARK: Servers

    private static func serverURI(of config: ConnectionConfig, _ hosts: [HostPort], primary: HostPort, usesSRV: Bool, includePassword: Bool) -> String {
        let hasSeveralHosts = (config.engine == .mongodb || config.engine == .postgres) && !usesSRV && !hosts.contains(where: \.isSocket)
        var result = scheme(of: config) + "://" + userinfo(of: config, includePassword: includePassword)
        // A socket goes in a parameter, as the tools write it.
        if !primary.isSocket { result += (hasSeveralHosts ? hosts : [primary]).map { host($0, showsPort: !usesSRV) }.joined(separator: ",") }
        let query = query((primary.isSocket ? socket(primary, of: config.engine) : [])
            + TLSParameters.parameters(for: config.tls, engine: config.engine, usesSRV: usesSRV, host: primary.reached(at: config.hostAddresses.first)) + options(of: config, includePassword: includePassword))

        if let database = config.database, !database.isEmpty, config.engine != .memcached {
            result += "/" + PercentEncoding.encode(database)
        } else if !query.isEmpty {
            // MongoDB drivers require the slash before the options.
            result += "/"
        }
        return result + query
    }

    private static func socket(_ host: HostPort, of engine: Engine) -> [(key: String, value: String)] {
        let port = host.port == engine.defaultPort ? [] : [(key: "port", value: String(host.port))]
        return engine == .mysql ? [(key: "socket", value: host.host)] : [(key: "host", value: host.host)] + port
    }

    private static func options(of config: ConnectionConfig, includePassword: Bool) -> [(key: String, value: String)] {
        config.options
            .filter { includePassword || !isSecret(key: $0.key, value: $0.value) }
            .sorted { $0.key < $1.key }
            .flatMap { key, value in
                let isRepeated = ConnectionParameters.normalized(key) == RepeatedOption.name
                return (isRepeated ? RepeatedOption.values(of: value) : [value]).map { (key: key, value: $0) }
            }
    }

    /// With its `?`, or empty.
    private static func query(_ parameters: [(key: String, value: String)]) -> String {
        guard !parameters.isEmpty else { return "" }
        return "?" + parameters.map { "\(PercentEncoding.encode($0.key))=\(PercentEncoding.encode($0.value, allowing: "/:,"))" }.joined(separator: "&")
    }

    private static func scheme(of config: ConnectionConfig) -> String {
        switch config.engine {
        case .postgres: "postgresql"
        case .mysql: "mysql"
        case .redis: [.disable, .prefer].contains(config.tls.mode) ? "redis" : "rediss"
        case .memcached: "memcached"
        case .mongodb: config.usesSRV ? "mongodb+srv" : "mongodb"
        case .sqlite: "sqlite"
        case .bigquery: "bigquery"
        }
    }

    private static func userinfo(of config: ConnectionConfig, includePassword: Bool) -> String {
        guard config.engine != .memcached else { return "" }
        let user = PercentEncoding.encode(config.username ?? "")
        let password = includePassword ? PercentEncoding.encode(config.password ?? "") : ""
        if !password.isEmpty { return "\(user):\(password)@" }
        // In a Redis URI, a lone word before `@` is the password.
        return user.isEmpty ? "" : config.engine == .redis ? "\(user):@" : "\(user)@"
    }

    private static func host(_ host: HostPort, showsPort: Bool) -> String {
        let name = host.host.contains(":") ? "[\(PercentEncoding.encode(host.host, allowing: ":"))]" : PercentEncoding.encode(host.host)
        return showsPort ? "\(name):\(host.port)" : name
    }

    /// `sslpassword`, `tlsCertificateKeyFilePassword`, `authMechanismProperties=AWS_SESSION_TOKEN:…`, `remote_encryption_key`
    private static func isSecret(key: String, value: String) -> Bool {
        let text = "\(key) \(value)".lowercased()
        return ["password", "passwd", "passphrase", "pwd", "secret", "token", "apikey", "api_key", "encryption_key", "encryptionkey", "credentials"].contains(where: text.contains)
    }

    // MARK: Services

    private static func fileURI(_ file: SQLiteFile) -> String {
        let parameters = (file.isReadOnly ? [(key: "mode", value: "ro")] : []) + (file.isImmutable ? [(key: "immutable", value: "1")] : [])
        return "file://" + PercentEncoding.encode(file.path, allowing: "/") + query(parameters)
    }

    private static func d1URI(_ database: D1Database, token: String?) -> String {
        "d1://\(PercentEncoding.encode(database.accountID))/\(PercentEncoding.encode(database.databaseID))" + query(token.map { [(key: "token", value: $0)] } ?? [])
    }

    private static func libSQLURI(of config: ConnectionConfig, _ address: HostPort, includePassword: Bool) -> String {
        let isPlain = config.tls.mode == .disable
        var parameters = isPlain ? [(key: "tls", value: "0")] : []
        if includePassword, let token = config.password { parameters.append((key: "authToken", value: token)) }
        return "libsql://" + host(address, showsPort: isPlain || address.port != ServiceKind.turso.defaultPort)
            + query(parameters + options(of: config, includePassword: includePassword))
    }

    private static func bigQueryURI(of config: ConnectionConfig, _ place: BigQueryProject, includePassword: Bool) -> String {
        var parameters: [(key: String, value: String)] = []
        func add(_ key: String, _ value: String?) { if let value { parameters.append((key, value)) } }
        add("location", place.location)
        add("billing_project_id", place.billingProject)
        if case .google(let credentials) = config.authentication {
            add("impersonate_service_account", credentials.impersonatedAccount)
            add("quota_project_id", credentials.quotaProject)
            if case .serviceAccount(let key) = credentials.source {
                // Empty when the key is left out. Without it, the string would log in as another user: the one of `gcloud`.
                add("credentials_base64", includePassword ? GoogleKeyFile.base64(key, project: place.project) : "")
            }
        }
        let dataset = place.dataset.map { "/" + PercentEncoding.encode($0) } ?? ""
        return "bigquery://\(PercentEncoding.encode(place.project, allowing: ":"))\(dataset)\(query(parameters))"
    }
}

extension GoogleKeyFile {
    /// The file again, with what other tools need of it.
    fileprivate static func base64(_ key: ServiceAccountKey, project: String) -> String {
        let fields = [("type", "service_account"), ("project_id", project), ("private_key_id", key.keyID), ("private_key", key.privateKey), ("client_email", key.email),
                      ("token_uri", "https://oauth2.googleapis.com/token")]
        let json = "{" + fields.map { "\(JSONText.quoted($0.0)):\(JSONText.quoted($0.1))" }.joined(separator: ",") + "}"
        return Data(json.utf8).base64EncodedString()
    }
}
