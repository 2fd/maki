/// The part of a version that decides what is compatible with what: `17` in 17.5, and `9.6` in 9.6.24.
struct PostgresRelease: Sendable, Hashable, Comparable, CustomStringConvertible {
    private let numbers: [Int]
    /// The rest of the version.
    let minor: Int

    /// - Parameter text: Starts with the version, as in `17.5 (Homebrew)`, `18beta1` and `11.2-YB-2.20`.
    init?(_ text: some StringProtocol) {
        let version = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }.split(separator: ".")
        let parts = version.prefix(3).compactMap { Int($0) }
        guard let first = parts.first, first > 0, parts.count == min(version.count, 3) else { return nil }
        let length = first < 10 ? 2 : 1
        numbers = Array(parts.prefix(length))
        minor = parts.dropFirst(length).first ?? 0
    }

    init(_ major: Int) { (numbers, minor) = ([major], 0) }

    var description: String { numbers.map(String.init).joined(separator: ".") }

    /// Two versions of the same release are equal here.
    static func == (left: Self, right: Self) -> Bool { left.numbers == right.numbers }
    static func < (left: Self, right: Self) -> Bool { left.numbers.lexicographicallyPrecedes(right.numbers) }
    func hash(into hasher: inout Hasher) { hasher.combine(numbers) }
}
