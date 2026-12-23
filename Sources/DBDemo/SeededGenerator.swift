import Foundation

/// SplitMix64. The standard library does not promise the same sequence across versions, and screenshots must not change.
struct SeededGenerator: Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    /// `items` must not be empty.
    mutating func pick<Item>(_ items: [Item]) -> Item { items[int(0...(items.count - 1))] }
    mutating func chance(_ percent: Int) -> Bool { int(1...100) <= percent }
    mutating func bytes(_ count: Int) -> [UInt8] { (0..<count).map { _ in UInt8(truncatingIfNeeded: next()) } }
    mutating func hex(_ count: Int) -> String { bytes((count + 1) / 2).map(Self.hexPair).joined().prefix(count).description }

    mutating func uuid() -> String {
        var bytes = bytes(16)
        bytes[6] = bytes[6] & 0x0F | 0x40
        bytes[8] = bytes[8] & 0x3F | 0x80
        let digits = bytes.map(Self.hexPair)
        return [0..<4, 4..<6, 6..<8, 8..<10, 10..<16].map { digits[$0].joined() }.joined(separator: "-")
    }

    private static func hexPair(_ byte: UInt8) -> String { (byte < 16 ? "0" : "") + String(byte, radix: 16) }
}

/// All demo dates hang from a fixed moment, so that screenshots never change.
enum DemoClock {
    /// 2026-12-18 18:00:00 UTC
    static let now = Date(timeIntervalSince1970: 1_797_616_800)

    static func ago(days: Int = 0, hours: Int = 0, seconds: Int = 0) -> Date {
        now.addingTimeInterval(-Double(days * 86_400 + hours * 3_600 + seconds))
    }

    /// `2026-12-18 18:00:00`
    static func text(_ date: Date, separator: Date.ISO8601FormatStyle.DateTimeSeparator = .space) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateTimeSeparator(separator).time(includingFractionalSeconds: false))
    }
}
