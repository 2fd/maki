import DBCore
import Foundation

/// What a query of BigQuery can read at most (BQ-3), as typed.
struct LimitFields: Hashable {
    enum Unit: Int64, Hashable, CaseIterable {
        case mebibytes = 20, gibibytes = 30, tebibytes = 40

        var bytes: Int64 { 1 << rawValue }
        var name: String {
            switch self {
            case .mebibytes: "MiB"
            case .gibibytes: "GiB"
            case .tebibytes: "TiB"
            }
        }
    }

    /// Empty for the default.
    var amount = ""
    var unit = Unit.gibibytes
    /// Kept as it is until the user changes it, because the text can be rounded.
    private var stored: QueryLimits?
    private var storedText: (amount: String, unit: Unit)? { stored?.bytesPerQuery.map(Self.text) }

    init() {}

    init(_ limits: QueryLimits?) {
        stored = limits
        if let storedText { (amount, unit) = storedText }
    }

    private static func text(for bytes: Int64) -> (amount: String, unit: Unit) {
        let unit = Unit.allCases.last { bytes >= $0.bytes } ?? .mebibytes
        let amount = (Decimal(bytes) / Decimal(unit.bytes)).formatted(.number.precision(.fractionLength(0...6)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
        return (amount, unit)
    }

    /// Like `ConnectionConfig.limits`: `nil` is the default of 1 GiB.
    var limits: QueryLimits? {
        if isStored { return stored }
        return bytes.map { QueryLimits(bytesPerQuery: $0) }
    }

    var maximumBytes: Int64 { max(0, limits?.bytesPerQuery ?? QueryLimits.defaultBytesPerQuery) }

    var problem: String? {
        if isStored || trimmed(amount).isEmpty { return nil }
        if let number = ambiguousNumber { return "“\(number)” can be two sizes. Type \(number.replacing(",", with: "")) or \(number.replacing(",", with: "."))." }
        guard let bytes else { return "Type a number of at most 1024 TiB." }
        return bytes < Self.minimum ? "Type at least 10 MiB, which is the least that BigQuery charges for." : nil
    }

    private var isStored: Bool {
        guard let storedText else { return trimmed(amount).isEmpty }
        return storedText == (amount, unit)
    }

    private static let minimum = 10 * Unit.mebibytes.bytes, maximum = 1024 * Unit.tebibytes.bytes

    /// `1,500`: the comma is for thousands or for decimals, depending on the country. With a point it is what the form writes by itself.
    private var ambiguousNumber: String? {
        let text = trimmed(amount), parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let isAmbiguous = parts.count == 2 && (1...6).contains(parts[0].utf8.count) && parts[1].utf8.count == 3 && parts.allSatisfy { $0.utf8.allSatisfy { (48...57).contains($0) } }
        return isAmbiguous ? text : nil
    }

    private var bytes: Int64? {
        guard ambiguousNumber == nil else { return nil }
        let text = trimmed(amount).replacing(",", with: ".")
        guard (1...12).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }), text.count(where: { $0 == "." }) <= 1, text != ".",
              let number = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        let bytes = number * Decimal(unit.bytes)
        return bytes <= Decimal(Self.maximum) ? NSDecimalNumber(decimal: bytes).int64Value : nil
    }
}
