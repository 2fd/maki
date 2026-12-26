import DBCore
import Foundation

/// Example connections for tests, previews and screenshots. The hosts are reserved names and the credentials are invented.
public enum DemoData {
    public static let connections: [ConnectionConfig] = [
        connection(1, "Shop local", .postgres, "localhost", user: "shop", database: "shop", environment: .local, color: .green, group: "Shop", access: .readWrite),
        connection(2, "Shop staging", .postgres, "db.staging.example.com", user: "shop_app", database: "shop", tls: .require,
                   environment: .staging, color: .orange, group: "Shop"),
        connection(3, "Shop production", .postgres, "db.example.com", user: "shop_readonly", database: "shop", tls: .verifyFull,
                   ssh: SSHConfig(host: "bastion.example.com", username: "deploy"), environment: .production, color: .red, group: "Shop", safeMode: .readOnly),
        connection(4, "Sessions cache", .redis, "cache.example.com", user: "default", database: "0", tls: .verifyFull,
                   environment: .production, color: .red, group: "Shop", safeMode: .confirmWrites),
        connection(5, "Page fragments", .memcached, "memcached.staging.example.com", tls: .disable, environment: .staging, color: .teal, group: "Shop"),
        connection(6, "Marketplace local", .mysql, "localhost", user: "root", database: "marketplace", environment: .local, color: .blue, group: "Marketplace"),
        connection(7, "Marketplace production", .mysql, "mysql.example.com", user: "reporting", database: "marketplace", tls: .verifyCA,
                   environment: .production, color: .red, group: "Marketplace", access: .off, safeMode: .confirmWrites),
        connection(8, "Reviews", .mongodb, "cluster0.example.com", user: "reviews_app", database: "reviews", tls: .verifyFull, usesSRV: true,
                   options: ["retryWrites": "true"], environment: .development, color: .purple, group: "Marketplace"),
        connection(9, "Local MongoDB", .mongodb, "localhost", database: "test", environment: .local),
        connection(10, "Local Redis", .redis, "localhost", database: "0", environment: .local, color: .yellow, access: AgentAccess(read: .allow, update: .allow, delete: .ask)),
        connection(11, "Analytics replica", .postgres, "replica.analytics.example.com", user: "analyst", database: "warehouse", tls: .require,
                   options: ["application_name": "database"], environment: .development, color: .pink),
    ]

    /// Connections that are not to a server, with the data of the same shop. They are apart until every screen can show them.
    ///
    /// The first `.bigquery` runs in a region whose price nobody knows, and the second one in the United States.
    public static let services: [ConnectionConfig] = [
        service(21, "Shop on this Mac", .file(SQLiteFile(path: "/Users/ada/Shop/shop.db")), environment: .local, color: .green, access: .readWrite),
        service(22, "Shop storefront", .d1(D1Database(accountID: "00000000000000000000000000000000", databaseID: "00000000-0000-4000-8000-000000000000")),
                token: "example-token", agents: AgentCredentials(password: "example-reader-token"), environment: .production, color: .orange),
        service(23, "Shop mirror", .libSQL, host: "shop.example.com", token: "example-token", environment: .staging, color: .teal),
        service(24, "Sales Europe", .bigQuery(BigQueryProject(project: "example-project", dataset: "shop", location: "EU")), google: google(),
                agents: AgentCredentials(authentication: google(as: "agents@example-project.iam.gserviceaccount.com")), limit: 50 << 30, environment: .production, color: .purple),
        service(25, "Sales United States", .bigQuery(BigQueryProject(project: "example-us", dataset: "shop", location: "US", billingProject: "example-billing")),
                google: google(), limit: 50 << 30, environment: .development, color: .blue),
    ]

    private static func service(_ number: UInt8, _ name: String, _ service: ConnectionService, host: String? = nil, token: String? = nil, google: Authentication? = nil,
                                agents: AgentCredentials? = nil, limit: Int64? = nil, environment: ConnectionEnvironment, color: ConnectionColor,
                                access: AgentAccess = .readOnly) -> ConnectionConfig {
        ConnectionConfig(id: id(number), name: name, engine: service.engine, hosts: host.map { [HostPort(host: $0, port: 443)] } ?? [],
                         password: token, tls: TLSConfig(mode: host == nil ? .disable : .verifyFull), environment: environment,
                         color: color, group: "Services", alias: ConnectionAlias.slugify(name), agentAccess: access, service: service,
                         authentication: google, agentCredentials: agents, limits: limit.map { QueryLimits(bytesPerQuery: $0) })
    }

    private static func google(as account: String? = nil) -> Authentication {
        .google(GoogleCredentials(source: .authorizedUser, impersonatedAccount: account))
    }

    private static func id(_ number: UInt8) -> UUID { UUID(uuid: (0xDE, 0xE0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, number)) }

    private static func connection(_ number: UInt8, _ name: String, _ engine: Engine, _ host: String, user: String? = nil, database: String? = nil,
                                   tls: TLSMode = .prefer, ssh: SSHConfig? = nil, usesSRV: Bool = false, options: [String: String] = [:],
                                   environment: ConnectionEnvironment, color: ConnectionColor = .gray, group: String? = nil,
                                   access: AgentAccess = .readOnly, safeMode: SafeMode = .off) -> ConnectionConfig {
        ConnectionConfig(id: id(number), name: name, engine: engine,
                         hosts: [HostPort(host: host, port: engine.defaultPort ?? 0)], usesSRV: usesSRV, username: user,
                         password: user == nil ? nil : "example-password", database: database, tls: TLSConfig(mode: tls), ssh: ssh, options: options,
                         environment: environment, color: color, group: group, alias: ConnectionAlias.slugify(name), agentAccess: access, safeMode: safeMode)
    }
}
