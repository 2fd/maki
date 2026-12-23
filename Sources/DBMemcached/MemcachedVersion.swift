/// Version from the `version` command, used to know which commands the server has. Proxies answer other texts, which are not a version.
struct MemcachedVersion: Sendable, Hashable, Comparable {
    private let parts: [Int]

    /// Accepts suffixes such as `1.6.21_ubuntu` and `1.6.10-rc1`.
    init?(_ text: String) {
        let numbers = text.split(separator: ".", omittingEmptySubsequences: false).prefix(3).map { part in
            Int(decimal: part.utf8.prefix { (0x30...0x39).contains($0) })
        }
        guard numbers.count == 3 else { return nil }
        parts = numbers.compactMap(\.self)
        guard parts.count == 3 else { return nil }
    }

    private init(_ parts: [Int]) { self.parts = parts }

    /// First version with the current replies of `mg` and `mn`.
    static let metaCommands = MemcachedVersion([1, 6, 0])
    /// First version that reads the length of `ms` where the documentation says; earlier ones took it from a flag.
    static let metaSet = MemcachedVersion([1, 6, 10])
    /// First version whose key list has an end. `lru_crawler metadump` exists since 1.4.31.
    static let metadumpEnd = MemcachedVersion([1, 5, 4])

    static func < (left: Self, right: Self) -> Bool { left.parts.lexicographicallyPrecedes(right.parts) }
}
