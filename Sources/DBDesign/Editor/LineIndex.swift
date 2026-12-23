import Foundation

/// Where each line starts, in UTF-16 offsets. Breaks are the ones the text system lays out as new lines.
struct LineIndex: Sendable, Equatable {
    /// Never empty: the first line starts at 0.
    private(set) var starts: [Int] = [0]

    /// - Parameter softBreaks: offsets of breaks that do not start a line of the source, in order.
    init(_ units: some Sequence<UInt16> = [], softBreaks: [Int] = []) {
        var isAfterReturn = false
        var remaining = softBreaks[...]
        for (offset, unit) in units.enumerated() {
            if isAfterReturn, unit == 0x0A {
                starts[starts.count - 1] = offset + 1
                isAfterReturn = false
                continue
            }
            if offset == remaining.first {
                remaining.removeFirst()
                continue
            }
            isAfterReturn = unit == 0x0D
            switch unit {
            case 0x0A, 0x0D, 0x85, 0x2028, 0x2029: starts.append(offset + 1)
            default: break
            }
        }
    }

    var count: Int { starts.count }

    /// Zero-based line that contains an offset.
    func line(at offset: Int) -> Int {
        var low = 0, high = starts.count
        while low + 1 < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low
    }
}
