import AppKit

/// Sends keys, clicks and commands to the controller; the rest is a normal table.
final class GridTableView: NSTableView {
    weak var controller: GridController?

    override func keyDown(with event: NSEvent) {
        if controller?.handleKey(event) != true { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let controller, controller.finishEditing() else { return }
        controller.willSelect(row: row(at: point), column: column(at: point))
        super.mouseDown(with: event)
        controller.didSelectWithMouse()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let controller, controller.finishEditing() else { return nil }
        return controller.menu(row: row(at: point), column: column(at: point))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, controller?.handleShortcut(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// The accessibility system calls it on the main thread, but its declaration does not say so.
    override var accessibilityFocusedUIElement: Any? {
        MainActor.assumeIsolated { controller?.focusedView } ?? super.accessibilityFocusedUIElement
    }

    @objc func copy(_ sender: Any?) { controller?.copySelection() }
    @objc func delete(_ sender: Any?) { controller?.deleteSelection() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): !selectedRowIndexes.isEmpty
        case #selector(delete(_:)): !selectedRowIndexes.isEmpty && controller?.canDelete == true
        default: super.validateUserInterfaceItem(item)
        }
    }
}

/// The table with the row numbers at its left.
final class GridContainerView: NSView {
    let table = GridTableView()
    let scrollView = NSScrollView()
    let gutter = GridGutter()
    var onLayout: (() -> Void)?
    var gutterWidth: CGFloat = 0 { didSet { if gutterWidth != oldValue { needsLayout = true } } }

    init() {
        super.init(frame: .zero)
        table.style = .plain
        table.rowHeight = Metrics.rowHeight
        table.intercellSpacing = .zero
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsTypeSelect = false
        table.headerView = GridHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: Metrics.barHeight))
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = Palette.surface.nsColor
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        gutter.table = table
        addSubview(scrollView)
        addSubview(gutter)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        gutter.frame = NSRect(x: 0, y: 0, width: min(gutterWidth, bounds.width), height: bounds.height)
        scrollView.frame = NSRect(x: gutter.frame.maxX, y: 0, width: bounds.width - gutter.frame.width, height: bounds.height)
        gutter.needsDisplay = true
        onLayout?()
    }
}

/// A flat bar: the header of the system is translucent, which is hard to read over dense data.
final class GridHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        Palette.surfaceBar.nsColor.setFill()
        bounds.fill()
        if let table = tableView {
            for index in table.tableColumns.indices where index != draggedColumn { draw(index, of: table, offset: 0, dirtyRect: dirtyRect) }
            if table.tableColumns.indices.contains(draggedColumn) { draw(draggedColumn, of: table, offset: draggedDistance, dirtyRect: dirtyRect) }
        }
        Palette.separator.nsColor.setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    private func draw(_ index: Int, of table: NSTableView, offset: CGFloat, dirtyRect: NSRect) {
        let frame = headerRect(ofColumn: index).offsetBy(dx: offset, dy: 0)
        guard frame.intersects(dirtyRect) else { return }
        if offset != 0 {
            Palette.surface.nsColor.setFill()
            frame.fill()
        }
        (table.tableColumns[index].headerCell as? GridHeaderCell)?.drawInterior(withFrame: frame, in: self)
        Palette.separator.nsColor.setFill()
        NSRect(x: frame.maxX - 1, y: frame.minY + 6, width: 1, height: frame.height - 12).fill()
    }
}
