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
        for (key, value) in pairs where !key.isEmpty { set(key, value) }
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

    private mutating func set(_ key: String, _ value: String) {
        let name = Self.normalized(key)
        if let first = remaining[key], name == RepeatedOption.name {
            // Each one is another choice, in order: the last one alone would mean something else.
            remaining[key] = RepeatedOption.joined([first, value])
        } else if remaining.updateValue(value, forKey: key) != nil {
            // The last one wins, as in libpq.
            hasDuplicates = true
        } else {
            spellings[name, default: []].append(key)
        }
    }

    /// Sets it unless it already has a value, however it is written.
    mutating func complete(_ key: String, _ value: String) {
        let written = spellings[Self.normalized(key)] ?? []
        guard !written.contains(where: { remaining[$0]?.isEmpty == false }) else { return }
        _ = take(Self.normalized(key))
        set(key, value)
    }

    func contains(_ names: String...) -> Bool { names.contains { spellings[$0] != nil } }

    /// The values that are not empty, of all the ways to write `name` (normalized).
    func values(of name: String) -> [String] { (spellings[name] ?? []).compactMap { remaining[$0] }.filter { !$0.isEmpty } }

    /// Removes the parameters and returns the first one that has a value, in the order of `names` (normalized).
    mutating func take(_ names: String...) -> String? { takeAll(names).first }

    /// Removes the parameters and returns the values that are not empty, in the order of `names` (normalized).
    mutating func takeAll(_ names: [String]) -> [String] {
        names.flatMap { spellings.removeValue(forKey: $0) ?? [] }.compactMap { remaining.removeValue(forKey: $0) }.filter { !$0.isEmpty }
    }

    /// `nil` when missing; a value that is not a clear "no" counts as yes.
    mutating func takeFlag(_ name: String) -> Bool? { take(name).map(Self.isOn) }

    static func isOn(_ value: String) -> Bool { !["false", "0", "no", "off"].contains(value.lowercased()) }

    static func normalized(_ key: String) -> String {
        key.lowercased().replacingScalars { $0 == "-" || $0 == "_" ? "" : nil }
    }
}

/// `readPreferenceTags`, the only option that a connection string of MongoDB repeats: each one is a set of tags, tried in order.
/// `ConnectionConfig.options` keeps them in one value.
enum RepeatedOption {
    static let name = "readpreferencetags"
    private static let separator = ";"

    static func joined(_ values: [String]) -> String { values.joined(separator: separator) }
    static func values(of value: String) -> [String] { value.components(separatedBy: separator) }
}

extension ConnectionConfig {
    /// The sets of tags of `readPreferenceTags` in their order, each as `name:value,name:value`. The empty one matches every server (ATL-2).
    public var readPreferenceTagSets: [String] {
        options.first { ConnectionParameters.normalized($0.key) == RepeatedOption.name }.map { RepeatedOption.values(of: $0.value) } ?? []
    }
}
