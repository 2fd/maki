import Foundation

/// What a URI scheme says about the connection (CON-2).
struct ConnectionScheme: Hashable {
    enum Service {
        case file, libSQL, d1, bigQuery
        /// `https` and `http`, which only mean something with the host of a service.
        case web
    }

    var engine: Engine
    var impliesTLS = false
    var usesSRV = false
    /// `nil` for the servers of an engine.
    var service: Service?

    init?(_ name: String) {
        switch name.lowercased() {
        case "postgres", "postgresql", "cockroachdb", "redshift": engine = .postgres
        case "mysql", "mysql2", "mariadb": engine = .mysql
        case "redis", "valkey": engine = .redis
        case "rediss", "valkeys": (engine, impliesTLS) = (.redis, true)
        case "memcached", "memcache": engine = .memcached
        case "mongodb": engine = .mongodb
        case "mongodb+srv": (engine, impliesTLS, usesSRV) = (.mongodb, true, true)
        case "sqlite", "sqlite3", "file": (engine, service) = (.sqlite, .file)
        case "libsql", "turso", "sqlite+libsql": (engine, impliesTLS, service) = (.sqlite, true, .libSQL)
        // `cloudflare_d1` too: a scheme has no `_`, so what is before it is left out.
        case "d1": (engine, impliesTLS, service) = (.sqlite, true, .d1)
        case "bigquery": (engine, impliesTLS, service) = (.bigquery, true, .bigQuery)
        case "https", "wss": (engine, impliesTLS, service) = (.sqlite, true, .web)
        case "http", "ws": (engine, service) = (.sqlite, .web)
        default:
            // SQLAlchemy names the driver in the scheme: `postgresql+asyncpg`, `mysql+pymysql`.
            guard let plus = name.firstIndex(of: "+"), let base = ConnectionScheme(String(name[..<plus])), base.engine.isSQL, base.service != .web
            else { return nil }
            self = base
        }
    }
}
