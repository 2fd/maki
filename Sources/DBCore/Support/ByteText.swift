import Foundation

/// In the units that BigQuery counts and charges with: a GiB has 1024 MiB. Files are in the ones of the Finder.
///
/// Without a separator of thousands, which in half of the world is the decimal one: `1,023 MiB` could be read as 1 MiB.
public enum ByteText {
    public static func size(_ bytes: Int64) -> String {
        var amount = Double(max(bytes, 0)), unit = "bytes"
        for larger in ["KiB", "MiB", "GiB", "TiB", "PiB"] where amount >= 1024 { (amount, unit) = (amount / 1024, larger) }
        return "\(amount.formatted(.number.precision(.fractionLength(0...1)).grouping(.never).locale(Locale(identifier: "en_US")))) \(unit)"
    }
}
