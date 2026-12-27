import DBCore
import Foundation

/// How a value looks in one line. The work is bounded whatever the size of the value.
struct GridCellText: Equatable {
    enum Style: Equatable { case value, null, serverDefault }

    var text: String
    var style: Style

    /// More than any column shows. Longer values end in an ellipsis and are read in the inspector.
    static let maximumLength = 400

    /// - Parameter formatted: what the user chose to see instead of the text of the value (DAT-8).
    init(_ value: DBValue?, isServerDefault: Bool = false, formatted: String? = nil) {
        switch value {
        case nil: (text, style) = ("", .value)
        case .null?: (text, style) = isServerDefault ? ("DEFAULT", .serverDefault) : ("NULL", .null)
        case .bytes(let data)?:
            let shown = data.prefix(Self.maximumLength / 2)
            let digits = shown.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
            (text, style) = ("0x" + digits + (shown.count < data.count ? "…" : ""), .value)
        case let value?: (text, style) = (formatted ?? Self.singleLine(value.displayText ?? ""), .value)
        }
    }

    /// Line breaks become `↵`, so that rows keep one line and the reader knows that there is more.
    static func singleLine(_ text: String) -> String {
        var line = String.UnicodeScalarView()
        var count = 0
        for scalar in text.unicodeScalars {
            if count == maximumLength {
                line.append("…")
                break
            }
            switch scalar {
            case "\n", "\u{2028}", "\u{2029}", "\u{85}": line.append("↵")
            case "\r": break
            case "\t": line.append(" ")
            case "\0"..."\u{1F}", "\u{7F}": line.append("\u{FFFD}")
            default: line.append(scalar)
            }
            count += 1
        }
        return String(line)
    }

    /// Read by VoiceOver, which would say nothing for an empty text.
    var spoken: String { style == .value && text.isEmpty ? "Empty" : text }
}

extension GridContent {
    /// Cheap for any number of rows: the same array in memory. False only means that the cells have to be compared.
    func isSame(as other: GridContent) -> Bool {
        let address = { (rows: [ResultRow]) in rows.withUnsafeBufferPointer(\.baseAddress) }
        return loadID == other.loadID && rows.count == other.rows.count && address(rows) == address(other.rows) && firstRowNumber == other.firstRowNumber
            && rowStatus == other.rowStatus && editedCells == other.editedCells && columns == other.columns
    }

    func cellText(at cell: GridCell, in format: ValueFormat = .init()) -> GridCellText {
        let value = value(at: cell), formatted = value.flatMap { format.text(for: $0, kind: columns[cell.column].kind, typeName: columns[cell.column].typeName) }
        return GridCellText(value, isServerDefault: rowStatus[cell.row] == .inserted && !editedCells.contains(cell), formatted: formatted)
    }

    func isRightAligned(_ cell: GridCell) -> Bool {
        columns.indices.contains(cell.column) && columns[cell.column].kind.isNumeric
    }

    /// ⌘C: the focused cell, or the selected rows as TSV when there are several. `nil` when nothing is selected.
    func copiedText(for selection: GridSelection) -> String? {
        if selection.rows.count <= 1, let cell = selection.cell, let value = value(at: cell) { return value.displayText ?? "NULL" }
        let rows = selection.rows.filter(self.rows.indices.contains).map { self.rows[$0] }
        guard !rows.isEmpty else { return nil }
        let result = ResultSet(columns: columns.map { ResultColumn(name: $0.name, typeName: $0.typeName, kind: $0.kind) }, rows: rows)
        return try? ResultExporter.string(from: result, format: .tsv, options: ExportOptions(includesHeader: false))
    }
}
