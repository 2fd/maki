import Foundation

public enum Engine: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case postgres, mysql, redis, memcached, mongodb

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .redis: "Redis"
        case .memcached: "Memcached"
        case .mongodb: "MongoDB"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .postgres: 5432
        case .mysql: 3306
        case .redis: 6379
        case .memcached: 11211
        case .mongodb: 27017
        }
    }

    public var isSQL: Bool { self == .postgres || self == .mysql }
    public var isKeyValue: Bool { self == .redis || self == .memcached }

    /// The databases of Redis only have a number, which says nothing by itself.
    public func databaseTitle(_ name: String) -> String { self == .redis ? "Database \(name)" : name }

    /// What one browsable object is called in the UI.
    public var objectNoun: (singular: String, plural: String) {
        switch self {
        case .postgres, .mysql: ("Table", "Tables")
        case .mongodb: ("Collection", "Collections")
        case .redis, .memcached: ("Key", "Keys")
        }
    }
}
