import AppKit

/// Row numbers. They stay in place while the columns scroll, select whole rows, and mark pending changes with a symbol.
final class GridGutter: NSView {
    weak var table: NSTableView?
    var firstRowNumber = 1
    var rowStatus: [Int: GridRowStatus] = [:]
    var onSelect: ((_ row: Int, _ modifiers: NSEvent.ModifierFlags) -> Void)?
    var onSelectAll: (() -> Void)?

    private static let symbolWidth: CGFloat = 12

    override var isFlipped: Bool { true }

    static func width(lastRowNumber: Int) -> CGFloat {
        let digits = max(String(max(lastRowNumber, 0)).count, 2)
        return ceil(CGFloat(digits) * Typography.gutter.advance(of: "0")) + symbolWidth + 2 * Spacing.small
    }

    private var headerHeight: CGFloat { table?.headerView?.frame.height ?? 0 }

    override func draw(_ dirtyRect: NSRect) {
        Palette.surfaceBar.nsColor.setFill()
        bounds.fill()
        drawRows()
        Palette.separator.nsColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        NSRect(x: 0, y: headerHeight - 1, width: bounds.width, height: 1).fill()
    }

    private func drawRows() {
        guard let table, table.numberOfRows > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: NSRect(x: 0, y: headerHeight, width: bounds.width, height: bounds.height - headerHeight)).addClip()
        guard let rows = Range(table.rows(in: table.visibleRect)) else { return }
        for row in rows {
            let frame = convert(table.rect(ofRow: row), from: table)
            if table.isRowSelected(row) {
                let hasFocus = table.rowView(atRow: row, makeIfNecessary: false)?.isEmphasized ?? false
                (hasFocus ? NSColor.controlAccentColor.withAlphaComponent(0.25) : .unemphasizedSelectedContentBackgroundColor).setFill()
                NSRect(x: 0, y: frame.minY, width: bounds.width, height: frame.height).fill(using: .sourceOver)
            }
            draw(row, in: NSRect(x: 0, y: frame.minY, width: bounds.width, height: frame.height), isSelected: table.isRowSelected(row))
        }
    }

    private func draw(_ row: Int, in frame: NSRect, isSelected: Bool) {
        let number = NSAttributedString(string: String(firstRowNumber + row), attributes: [
            .font: isSelected ? Typography.gutterEmphasized : Typography.gutter,
            .foregroundColor: (isSelected ? Palette.text : Palette.textSecondary).nsColor])
        let size = number.size()
        number.draw(at: NSPoint(x: frame.maxX - size.width - Spacing.small, y: frame.minY + ((frame.height - size.height) / 2).rounded()))
        guard let status = rowStatus[row], let symbol = status.symbol else { return }
        symbol.drawFlipped(at: NSPoint(x: Spacing.xSmall + (Self.symbolWidth - symbol.size.width) / 2, y: frame.midY - symbol.size.height / 2))
    }

    override func mouseDown(with event: NSEvent) {
        guard let table else { return }
        let point = convert(event.locationInWindow, from: nil)
        if point.y < headerHeight { return onSelectAll?() ?? () }
        let row = table.row(at: NSPoint(x: 0, y: table.convert(point, from: self).y))
        if row >= 0 { onSelect?(row, event.shortcutModifiers) }
    }

    // The table already says the position and state of each row.
    override func isAccessibilityElement() -> Bool { false }
}

private extension GridRowStatus {
    @MainActor var symbol: NSImage? {
        let (name, color) = switch self {
        case .inserted: ("plus", Palette.success)
        case .edited: ("pencil", Palette.warning)
        case .deleted: ("minus", Palette.danger)
        }
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .bold).applying(.init(paletteColors: [color.nsColor])))
    }
}
