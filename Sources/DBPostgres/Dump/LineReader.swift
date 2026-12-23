import Foundation

/// Cuts the output of a program into lines. Of a line that is too long, only the start is kept.
struct LineReader {
    private static let maximumLength = 16 << 10
    private var line: [UInt8] = []

    mutating func add(_ data: Data, _ body: (String) -> Void) {
        for (index, piece) in data.split(separator: 0x0A, omittingEmptySubsequences: false).enumerated() {
            if index > 0 { finish(body) }
            line.append(contentsOf: piece.prefix(Self.maximumLength - line.count))
        }
    }

    /// Call it at the end, for a last line that does not end.
    mutating func finish(_ body: (String) -> Void) {
        body(String(decoding: line, as: UTF8.self))
        line.removeAll(keepingCapacity: true)
    }
}

extension StringProtocol {
    /// Text of a program or a file in a message for people: in one line, short, and without characters that change how the rest is shown.
    func forDisplay(limit: Int) -> String {
        let scalars = unicodeScalars.prefix(limit).map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: " "
            default: scalar
            }
        }
        return String(String.UnicodeScalarView(scalars)).split(separator: " ").joined(separator: " ")
    }
}
