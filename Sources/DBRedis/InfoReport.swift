import DBCore

/// The text of `INFO`: `# Section` headers and `field:value` lines.
struct InfoReport: Sendable, Hashable {
    struct Entry: Sendable, Hashable {
        var section: String
        var field: String
        var value: String
    }

    private(set) var entries: [Entry] = []

    init(_ text: String) {
        var section = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") {
                section = line.dropFirst().trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                entries.append(Entry(section: section, field: String(line[..<colon]), value: String(line[line.index(after: colon)...])))
            }
        }
    }

    subscript(field: String) -> String? { entries.first { $0.field == field }?.value }

    /// Numbers of the databases with keys: `db0:keys=2,expires=0,avg_ttl=0`.
    var databasesWithKeys: [Int] {
        entries.compactMap { $0.field.hasPrefix("db") && $0.value.hasPrefix("keys=") ? Int($0.field.dropFirst(2)) : nil }
    }

    /// Compatible servers also report the Redis version they imitate, so their own field goes first.
    var serverInfo: ServerInfo? {
        for (field, product) in [("valkey_version", "Valkey"), ("dragonfly_version", "Dragonfly"), ("upstash_version", "Upstash"),
                                 ("garnet_version", "Garnet")] {
            if let version = self[field] { return ServerInfo(product: product, version: Self.plain(version)) }
        }
        guard let version = self["redis_version"] else { return nil }
        let isKeyDB = self["executable"]?.split(separator: "/").last?.hasPrefix("keydb") ?? false
        return ServerInfo(product: isKeyDB ? "KeyDB" : "Redis", version: version)
    }

    /// Dragonfly writes `df-v1.23.0`.
    private static func plain(_ version: String) -> String {
        let digits = version.drop { !$0.isNumber }
        return digits.isEmpty ? version : String(digits)
    }
}
