import AppKit
import DBCore
import struct DBCore.SortOrder

final class GridTableColumn: NSTableColumn {
    /// Position in `GridContent.columns`.
    let index: Int

    init(index: Int, column: GridColumn) {
        self.index = index
        super.init(identifier: NSUserInterfaceItemIdentifier("column-\(index)"))
        headerCell = GridHeaderCell(column: column)
        headerToolTip = [column.name, column.typeName, column.isPrimaryKey ? "primary key" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        minWidth = 40
        maxWidth = 4000
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Position among the sorted columns, from 1. The number is only shown when there are several.
    func showSort(_ order: SortOrder?, position: Int?) {
        guard let cell = headerCell as? GridHeaderCell else { return }
        let sort = order.map { GridHeaderCell.Sort(isAscending: $0.ascending, position: position) }
        guard cell.model?.sort != sort else { return }
        cell.model?.sort = sort
        cell.setAccessibilitySortDirection(order.map { $0.ascending ? .ascending : .descending } ?? .unknown)
        tableView?.headerView?.needsDisplay = true
    }
}

/// Name, type, key and sort order of a column.
final class GridHeaderCell: NSTableHeaderCell {
    struct Sort: Equatable {
        var isAscending: Bool
        var position: Int?
    }

    /// AppKit copies header cells byte by byte while a column is dragged, which breaks Swift properties. This object travels in
    /// `representedObject`, which AppKit copies well.
    final class Model: NSObject {
        let column: GridColumn
        var sort: Sort?
        init(column: GridColumn) { self.column = column }
    }

    var model: Model? { representedObject as? Model }

    init(column: GridColumn) {
        super.init(textCell: column.name)
        representedObject = Model(column: column)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard let model else { return }
        var frame = cellFrame.insetBy(dx: GridCellView.inset, dy: 0)
        if let sort = model.sort { frame.size.width -= draw(sort, atEndOf: frame) + Spacing.xSmall }
        let title = Self.title(of: model.column)
        let size = title.size()
        if model.column.isPrimaryKey, let key = Self.symbol("key.fill", weight: .regular, color: Palette.warning) {
            let space = key.size.width + Spacing.xSmall
            // Next to the name, also when the title is on the right.
            let start = model.column.kind.isNumeric ? max(frame.maxX - size.width - space, frame.minX) : frame.minX
            key.drawFlipped(at: NSPoint(x: start, y: frame.midY - key.size.height / 2))
            frame = NSRect(x: start + space, y: frame.minY, width: frame.maxX - start - space, height: frame.height)
        }
        guard frame.width > 0 else { return }
        title.draw(with: NSRect(x: frame.minX, y: frame.midY - size.height / 2, width: frame.width, height: size.height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Returns the width it took.
    private func draw(_ sort: Sort, atEndOf frame: NSRect) -> CGFloat {
        var width: CGFloat = 0
        if let position = sort.position {
            let number = NSAttributedString(string: String(position), attributes: [.font: Typography.gutterEmphasized, .foregroundColor: Palette.text.nsColor])
            let size = number.size()
            number.draw(at: NSPoint(x: frame.maxX - size.width, y: frame.midY - size.height / 2))
            width = size.width + 2
        }
        guard let arrow = Self.symbol(sort.isAscending ? "chevron.up" : "chevron.down", weight: .bold, color: Palette.text) else { return width }
        arrow.drawFlipped(at: NSPoint(x: frame.maxX - width - arrow.size.width, y: frame.midY - arrow.size.height / 2))
        return width + arrow.size.width
    }

    private static func symbol(_ name: String, weight: NSFont.Weight, color: ThemeColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: weight).applying(.init(paletteColors: [color.nsColor])))
    }

    private static func title(of column: GridColumn) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = column.kind.isNumeric ? .right : .left
        let title = NSMutableAttributedString(string: column.name, attributes: [
            .font: Typography.columnName, .foregroundColor: Palette.text.nsColor, .paragraphStyle: style])
        if !column.typeName.isEmpty {
            title.append(NSAttributedString(string: "  " + column.typeName, attributes: [
                .font: Typography.columnType, .foregroundColor: Palette.textSecondary.nsColor, .paragraphStyle: style]))
        }
        return title
    }

    /// Width that shows the title, the key and room for the sort order.
    static func width(for column: GridColumn) -> CGFloat {
        ceil(title(of: column).size().width) + 2 * GridCellView.inset + (column.isPrimaryKey ? 18 : 0) + 28
    }
}

extension NSImage {
    /// Draws in a flipped view at the natural size.
    func drawFlipped(at point: NSPoint) {
        draw(in: NSRect(origin: point, size: size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
