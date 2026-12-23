import Foundation

/// Writes a connection as a URI (CON-7). `ConnectionStringParser` reads it back to the same connection, except for what a
/// URI cannot carry: the SSH tunnel and the settings of this app (name, color, access, …).
public enum ConnectionStringFormatter {
    /// Without the password, options that look like secrets are left out too.
    public static func string(from config: ConnectionConfig, includePassword: Bool) -> String {
        var result = scheme(of: config) + "://" + userinfo(of: config, includePassword: includePassword)
        let hosts = config.engine == .mongodb && !config.usesSRV ? config.hosts : [config.primaryHost]
        result += hosts.map { host($0, showsPort: !config.usesSRV) }.joined(separator: ",")

        let tls = TLSParameters.parameters(for: config.tls, engine: config.engine, usesSRV: config.usesSRV, host: config.primaryHost)
        let options = config.options
            .filter { includePassword || !isSecret(key: $0.key, value: $0.value) }
            .sorted { $0.key < $1.key }
        let query = (tls + options.map { ($0.key, $0.value) })
            .map { "\(PercentEncoding.encode($0.key))=\(PercentEncoding.encode($0.value, allowing: "/:,"))" }
            .joined(separator: "&")

        if let database = config.database, !database.isEmpty, config.engine != .memcached {
            result += "/" + PercentEncoding.encode(database)
        } else if !query.isEmpty {
            // MongoDB drivers require the slash before the options.
            result += "/"
        }
        return query.isEmpty ? result : "\(result)?\(query)"
    }

    private static func scheme(of config: ConnectionConfig) -> String {
        switch config.engine {
        case .postgres: "postgresql"
        case .mysql: "mysql"
        case .redis: [.disable, .prefer].contains(config.tls.mode) ? "redis" : "rediss"
        case .memcached: "memcached"
        case .mongodb: config.usesSRV ? "mongodb+srv" : "mongodb"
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

    /// `sslpassword`, `tlsCertificateKeyFilePassword`, `authMechanismProperties=AWS_SESSION_TOKEN:…`
    private static func isSecret(key: String, value: String) -> Bool {
        let text = "\(key) \(value)".lowercased()
        return ["password", "passwd", "passphrase", "pwd", "secret", "token", "apikey", "api_key"].contains(where: text.contains)
    }
}
