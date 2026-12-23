import Foundation

/// Parameters of a connection string. Lookups ignore case, `-` and `_`, because every client spells them differently
/// (`ssl-mode`, `sslMode`, `ssl_mode`).
struct ConnectionParameters {
    /// Values by key as written.
    private(set) var remaining: [String: String] = [:]
    private(set) var hasDuplicates = false
    /// Keys as written, by normalized key.
    private var spellings: [String: [String]] = [:]

    init(_ pairs: [(key: String, value: String)]) {
        for (key, value) in pairs where !key.isEmpty {
            // The last one wins, as in libpq.
            if remaining.updateValue(value, forKey: key) != nil {
                hasDuplicates = true
            } else {
                spellings[Self.normalized(key), default: []].append(key)
            }
        }
    }

    init(query: Scalars) {
        self.init(query.split(separator: "&").map { pair in
            guard let equals = pair.firstIndex(of: "=") else {
                // A bare `?ssl` turns it on.
                let key = PercentEncoding.decode(pair).text
                return (key, ["ssl", "tls"].contains(key) ? "true" : "")
            }
            return (PercentEncoding.decode(pair[..<equals]).text, PercentEncoding.decode(pair[(equals + 1)...]).text)
        })
    }

    /// Removes the parameters and returns the first one that has a value, in the order of `names` (normalized).
    mutating func take(_ names: String...) -> String? {
        let values = names.flatMap { spellings.removeValue(forKey: $0) ?? [] }.compactMap { remaining.removeValue(forKey: $0) }
        return values.first { !$0.isEmpty }
    }

    /// `nil` when missing; a value that is not a clear "no" counts as yes.
    mutating func takeFlag(_ name: String) -> Bool? {
        take(name).map { !["false", "0", "no", "off"].contains($0.lowercased()) }
    }

    private static func normalized(_ key: String) -> String {
        key.lowercased().replacingScalars { $0 == "-" || $0 == "_" ? "" : nil }
    }
}
