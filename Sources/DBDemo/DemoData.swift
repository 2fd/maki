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
        connection(10, "Local Redis", .redis, "localhost", database: "0", environment: .local, color: .yellow, access: .readWrite),
        connection(11, "Analytics replica", .postgres, "replica.analytics.example.com", user: "analyst", database: "warehouse", tls: .require,
                   options: ["application_name": "database"], environment: .development, color: .pink),
    ]

    private static func connection(_ number: UInt8, _ name: String, _ engine: Engine, _ host: String, user: String? = nil, database: String? = nil,
                                   tls: TLSMode = .prefer, ssh: SSHConfig? = nil, usesSRV: Bool = false, options: [String: String] = [:],
                                   environment: ConnectionEnvironment, color: ConnectionColor = .gray, group: String? = nil,
                                   access: AgentAccess = .readOnly, safeMode: SafeMode = .off) -> ConnectionConfig {
        ConnectionConfig(id: UUID(uuid: (0xDE, 0xE0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, number)), name: name, engine: engine,
                         hosts: [HostPort(host: host, port: engine.defaultPort)], usesSRV: usesSRV, username: user,
                         password: user == nil ? nil : "example-password", database: database, tls: TLSConfig(mode: tls), ssh: ssh, options: options,
                         environment: environment, color: color, group: group, alias: ConnectionAlias.slugify(name), agentAccess: access, safeMode: safeMode)
    }
}
