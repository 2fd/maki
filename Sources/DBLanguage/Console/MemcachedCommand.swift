import Foundation

/// A memcached text protocol command. Classification and execution use this value, never the text again (RO-7).
public enum MemcachedCommand: Sendable, Hashable {
    public static let maximumKeyLength = 250

    /// Any other key could end the command line and start another command. The parser checks it; code that builds commands
    /// from other sources must check it too.
    public static func isValidKey(_ key: Data) -> Bool {
        !key.isEmpty && key.count <= maximumKeyLength && !key.contains(where: isSeparator)
    }

    static func isSeparator(_ byte: UInt8) -> Bool { byte <= 0x20 || byte == 0x7F }

    /// `get`, or `gets` when `withCAS`.
    case get(keys: [Data], withCAS: Bool)
    /// `gat`, or `gats` when `withCAS`. Changes the expiration, so it is a write.
    case getAndTouch(expiration: Int64, keys: [Data], withCAS: Bool)
    case store(MemcachedStorage)
    case delete(key: Data)
    case increment(key: Data, by: UInt64)
    case decrement(key: Data, by: UInt64)
    case touch(key: Data, expiration: Int64)
    case flushAll(delay: UInt32?)
    /// `stats reset` and `stats detail on|off` change the server.
    case stats(arguments: [String])
    case version
    case verbosity(level: UInt32)
    /// `lru_crawler metadump`, with `all`, `hash` or a comma separated list of slab classes.
    case metadump(classes: String)
    case meta(MemcachedMeta)

    /// Exact bytes for the server, including the data block.
    public var wireData: Data {
        var data = Data()
        func line(_ verb: String, _ fields: [Data] = []) {
            data.append(contentsOf: verb.utf8)
            for field in fields {
                data.append(0x20)
                data.append(field)
            }
            data.append(contentsOf: [0x0D, 0x0A])
        }
        func block(_ value: Data) {
            data.append(value)
            data.append(contentsOf: [0x0D, 0x0A])
        }
        func text(_ value: some LosslessStringConvertible) -> Data { Data(value.description.utf8) }

        switch self {
        case .get(let keys, let withCAS): line(withCAS ? "gets" : "get", keys)
        case .getAndTouch(let expiration, let keys, let withCAS): line(withCAS ? "gats" : "gat", [text(expiration)] + keys)
        case .store(let item):
            let header = [item.key, text(item.flags), text(item.expiration), text(item.value.count)]
            line(item.verb.name, header + (item.verb.casUnique.map { [text($0)] } ?? []))
            block(item.value)
        case .delete(let key): line("delete", [key])
        case .increment(let key, let delta): line("incr", [key, text(delta)])
        case .decrement(let key, let delta): line("decr", [key, text(delta)])
        case .touch(let key, let expiration): line("touch", [key, text(expiration)])
        case .flushAll(let delay): line("flush_all", delay.map { [text($0)] } ?? [])
        case .stats(let arguments): line("stats", arguments.map { text($0) })
        case .version: line("version")
        case .verbosity(let level): line("verbosity", [text(level)])
        case .metadump(let classes): line("lru_crawler", [text("metadump"), text(classes)])
        case .meta(let meta):
            let length = meta.value.map { [text($0.count)] } ?? []
            line(meta.verb.rawValue, (meta.key.map { [$0] } ?? []) + length + meta.flags.map { text($0) })
            if let value = meta.value { block(value) }
        }
        return data
    }
}

public struct MemcachedStorage: Sendable, Hashable {
    public enum Verb: Sendable, Hashable {
        case set, add, replace, append, prepend
        case cas(unique: UInt64)

        var casUnique: UInt64? { if case .cas(let unique) = self { unique } else { nil } }
        var name: String {
            switch self {
            case .set: "set"
            case .add: "add"
            case .replace: "replace"
            case .append: "append"
            case .prepend: "prepend"
            case .cas: "cas"
            }
        }
    }

    public var verb: Verb
    public var key: Data
    public var flags: UInt32
    public var expiration: Int64
    public var value: Data

    /// `key` must satisfy `MemcachedCommand.isValidKey`.
    public init(verb: Verb, key: Data, flags: UInt32 = 0, expiration: Int64 = 0, value: Data) {
        self.verb = verb
        self.key = key
        self.flags = flags
        self.expiration = expiration
        self.value = value
    }
}

/// `mg`, `ms`, `md`, `ma`, `mn` and `me`. Any flag may change the item: `mg key T30` updates its expiration.
public struct MemcachedMeta: Sendable, Hashable {
    public enum Verb: String, Sendable, Hashable, CaseIterable {
        case get = "mg", set = "ms", delete = "md", arithmetic = "ma", noop = "mn", debug = "me"
    }

    public let verb: Verb
    /// Only `mn` has no key.
    public let key: Data?
    /// One letter with an optional argument each, as written.
    public let flags: [String]
    /// Only for `ms`.
    public let value: Data?
}
