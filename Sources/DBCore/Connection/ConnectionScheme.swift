import Foundation

/// What a URI scheme says about the connection (CON-2).
struct ConnectionScheme: Hashable {
    var engine: Engine
    var impliesTLS = false
    var usesSRV = false

    init?(_ name: String) {
        switch name.lowercased() {
        case "postgres", "postgresql", "cockroachdb", "redshift": engine = .postgres
        case "mysql", "mysql2", "mariadb": engine = .mysql
        case "redis", "valkey": engine = .redis
        case "rediss", "valkeys": (engine, impliesTLS) = (.redis, true)
        case "memcached", "memcache": engine = .memcached
        case "mongodb": engine = .mongodb
        case "mongodb+srv": (engine, impliesTLS, usesSRV) = (.mongodb, true, true)
        default:
            // SQLAlchemy names the driver in the scheme: `postgresql+asyncpg`, `mysql+pymysql`.
            guard let plus = name.firstIndex(of: "+"), let base = ConnectionScheme(String(name[..<plus])), base.engine.isSQL
            else { return nil }
            self = base
        }
    }
}
