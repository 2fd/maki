import Foundation

public enum KeyType: String, Sendable, Hashable, Codable {
    case string, hash, list, set, sortedSet, stream, other
}

public struct KeyInfo: Sendable, Hashable, Identifiable {
    /// Key as text; bytes that are not UTF-8 are shown as `\xNN` and `rawKey` keeps the original.
    public var name: String
    public var rawKey: Data
    public var type: KeyType
    /// `nil` means the key does not expire.
    public var ttl: Duration?
    public var sizeBytes: Int?
    public init(name: String, rawKey: Data, type: KeyType, ttl: Duration? = nil, sizeBytes: Int? = nil) {
        self.name = name
        self.rawKey = rawKey
        self.type = type
        self.ttl = ttl
        self.sizeBytes = sizeBytes
    }
    public var id: Data { rawKey }
}

public struct KeyPage: Sendable, Hashable {
    public var keys: [KeyInfo]
    /// Opaque; `nil` when the scan is complete.
    public var nextCursor: String?
    public init(keys: [KeyInfo], nextCursor: String?) { self.keys = keys; self.nextCursor = nextCursor }
}

public struct KeyDetail: Sendable, Hashable {
    public var info: KeyInfo
    /// The value as a grid: string → `value`; hash → `field`,`value`; list → `index`,`value`; set → `member`;
    /// sorted set → `member`,`score`; stream → `id`,`fields`.
    public var content: ResultSet
    /// Total elements when the content was cut by the limit.
    public var totalCount: Int?
    /// `flags`, `cas`, `encoding`, … shown in the inspector.
    public var attributes: [String: String]
    public init(info: KeyInfo, content: ResultSet, totalCount: Int? = nil, attributes: [String: String] = [:]) {
        self.info = info
        self.content = content
        self.totalCount = totalCount
        self.attributes = attributes
    }
}

/// On Redis, a change to a key that is not there throws `DBError.conflict`: it expired or was deleted, and creating it again would leave
/// it without its expiration and with only a part of its value.
public enum KeyMutation: Sendable, Hashable {
    /// Keeps the current TTL. Memcached also stores a key that does not exist.
    case setString(key: Data, value: Data)
    /// Adds the field if the hash does not have it.
    case setHashField(key: Data, field: Data, value: Data)
    case deleteHashField(key: Data, field: Data)
    /// `nil` removes the expiration.
    case setTTL(key: Data, ttl: Duration?)
    case rename(key: Data, to: Data)
    case delete(keys: [Data])
}
