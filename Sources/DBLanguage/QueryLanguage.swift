import DBCore

/// What the editor and the console of an engine accept.
public enum QueryLanguage: Sendable, Hashable {
    case sql(SQLDialect)
    case redis
    case memcached
    case mongo

    public init(engine: Engine) {
        switch engine {
        case .postgres: self = .sql(.postgres)
        case .mysql: self = .sql(.mysql)
        case .redis: self = .redis
        case .memcached: self = .memcached
        case .mongodb: self = .mongo
        case .sqlite: self = .sql(.sqlite)
        case .bigquery: self = .sql(.bigquery)
        }
    }

    public var sqlDialect: SQLDialect? {
        if case .sql(let dialect) = self { dialect } else { nil }
    }
}
