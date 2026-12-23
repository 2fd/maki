import DBCore
import DBDesign
import Foundation

/// When a key stops existing. The server only says how much is left, so the moment is fixed when the key is read.
enum Expiry: Sendable, Hashable {
    case never
    case at(Date)
    /// The server is too old to tell.
    case unknown

    /// `nil` when it does not expire, or nobody knows.
    func remaining(at now: Date) -> Duration? {
        guard case .at(let date) = self else { return nil }
        return .seconds(max(date.timeIntervalSince(now), 0))
    }
}

/// A key as it was when it was read.
struct LoadedKey: Sendable, Hashable, Identifiable {
    private(set) var info: KeyInfo
    let expiry: Expiry

    init(_ info: KeyInfo, isExpiryKnown: Bool = true, at now: Date = .now) {
        self.info = info
        // Longer than any life, and far from the limits of a date.
        let seconds = info.ttl.map { min(max($0 / .seconds(1), 0), 1e11) }
        expiry = isExpiryKnown ? seconds.map { .at(now.addingTimeInterval($0)) } ?? .never : .unknown
    }

    init(_ detail: KeyDetail) { self.init(detail.info, isExpiryKnown: detail.attributes["ttl"] != "unknown") }

    var id: Data { info.rawKey }
    var name: String { info.name }

    /// - Parameter new: a text that the user typed.
    func renamed(to new: Data) -> LoadedKey {
        var key = self
        (key.info.rawKey, key.info.name) = (new, String(decoding: new, as: UTF8.self))
        return key
    }
}

extension KeyType {
    /// Short, for a badge.
    var tag: String {
        switch self {
        case .string: "STR"
        case .hash: "HASH"
        case .list: "LIST"
        case .set: "SET"
        case .sortedSet: "ZSET"
        case .stream: "STREAM"
        case .other: "OTHER"
        }
    }

    /// Four letters at most, for a list.
    var shortTag: String {
        switch self {
        case .stream: "STRM"
        case .other: "···"
        case .string, .hash, .list, .set, .sortedSet: tag
        }
    }

    var noun: String {
        switch self {
        case .string: "string"
        case .hash: "hash"
        case .list: "list"
        case .set: "set"
        case .sortedSet: "sorted set"
        case .stream: "stream"
        case .other: "key"
        }
    }

    /// What it is made of.
    var elementNoun: (singular: String, plural: String) {
        switch self {
        case .hash: ("field", "fields")
        case .list: ("element", "elements")
        case .set, .sortedSet: ("member", "members")
        case .stream: ("entry", "entries")
        case .string, .other: ("value", "values")
        }
    }

    /// Only helps to scan a list: the tag always says it too.
    var color: ThemeColor {
        switch self {
        case .string: Palette.syntax(.string)
        case .hash: Palette.syntax(.number)
        case .list: Palette.syntax(.function)
        case .set: Palette.syntax(.parameter)
        case .sortedSet: Palette.syntax(.keyword)
        case .stream, .other: Palette.textSecondary
        }
    }
}

extension Duration {
    /// The largest unit: `45 s`, `15 min`, `3 h`, `7 d`. Rounded up, so that a key with a second left does not have none.
    var compactText: String {
        let seconds = Int((self / .seconds(1)).rounded(.up))
        return switch seconds {
        case ..<60: "\(seconds) s"
        case ..<3_600: "\(seconds / 60) min"
        case ..<86_400: "\(seconds / 3_600) h"
        case ..<(1_000 * 86_400): "\(seconds / 86_400) d"
        default: "\((seconds / (365 * 86_400)).formatted()) y"
        }
    }

    /// The two largest units: `14 min 59 s`, `2 d 3 h`.
    var remainingText: String {
        let seconds = Int((self / .seconds(1)).rounded(.up))
        let units = [(seconds / 86_400, "d"), (seconds % 86_400 / 3_600, "h"), (seconds % 3_600 / 60, "min"), (seconds % 60, "s")]
        guard let first = units.firstIndex(where: { $0.0 > 0 }) else { return "0 s" }
        return units[first...].prefix(2).filter { $0.0 > 0 }.map { "\($0.0.formatted()) \($0.1)" }.joined(separator: " ")
    }
}

extension Int {
    /// `226 B`, `1.2 KB`, `46 MB`
    var sizeText: String {
        var size = Double(Swift.max(self, 0)), unit = 0
        while size >= 1_024, unit < 4 { (size, unit) = (size / 1_024, unit + 1) }
        return "\(size.formatted(.number.precision(.fractionLength(0...(unit > 0 && size < 10 ? 1 : 0))))) \(["B", "KB", "MB", "GB", "TB"][unit])"
    }

    /// `1 field`, `640 fields`
    func counted(_ noun: (singular: String, plural: String)) -> String { "\(formatted()) \(self == 1 ? noun.singular : noun.plural)" }
}
