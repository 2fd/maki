import Foundation

/// Columns aligned with spaces, for a terminal.
struct TextTable: Sendable {
    /// Longer cells are printed whole but do not widen the column: otherwise one huge cell would pad every row.
    private static let maximumWidth = 60

    private struct Cell { var text: String, width: Int }

    private let isNumeric: [Bool]
    private let header: [Cell]
    private var rows: [[Cell]] = []
    private var widths: [Int]

    init(columns: [ResultColumn]) {
        isNumeric = columns.map(\.kind.isNumeric)
        header = columns.map { Self.cell($0.name) }
        widths = header.map { min($0.width, Self.maximumWidth) }
    }

    mutating func append(_ values: [DBValue]) {
        let cells = values.map { Self.cell($0.displayText ?? "NULL") }
        for (index, cell) in cells.enumerated() { widths[index] = max(widths[index], min(cell.width, Self.maximumWidth)) }
        rows.append(cells)
    }

    func write(to output: inout some TextOutputStream) {
        guard !header.isEmpty else { return }
        output.write(line(header))
        output.write(widths.map { String(repeating: "-", count: $0) }.joined(separator: "-+-") + "\n")
        for row in rows { output.write(line(row)) }
    }

    private func line(_ cells: [Cell]) -> String {
        let padded = cells.enumerated().map { index, cell in
            let padding = String(repeating: " ", count: max(0, widths[index] - cell.width))
            if isNumeric[index] { return padding + cell.text }
            return index == cells.count - 1 ? cell.text : cell.text + padding
        }
        return padded.joined(separator: " | ") + "\n"
    }

    /// Escapes what could move the cursor, change colors or reorder the text of a terminal.
    private static func cell(_ text: String) -> Cell {
        let safe = text.replacingScalars { scalar in
            switch scalar {
            case "\n": "\\n"
            case "\r": "\\r"
            case "\t": "\\t"
            default:
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator: "\\u{\(String(scalar.value, radix: 16))}"
                case .format where scalar.properties.isBidiControl: "\\u{\(String(scalar.value, radix: 16))}"
                default: nil
                }
            }
        }
        return Cell(text: safe, width: safe.reduce(0) { $0 + width(of: $1) })
    }

    /// Terminals draw East Asian characters and emoji in two cells.
    private static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x4DBF, 0x4E00...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F,
             0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1FAFF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}
