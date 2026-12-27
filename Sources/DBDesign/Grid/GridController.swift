import AppKit
import DBCore
import struct DBCore.SortOrder

/// Connects the table with the inputs of `DataGrid`. The host owns the data and the selection; this object owns the focused
/// cell, the editor and the columns.
@MainActor
final class GridController: NSObject {
    let container = GridContainerView()
    var table: GridTableView { container.table }
    private(set) var input: GridInputs
    var content: GridContent { input.content }

    /// The cell with the keyboard focus.
    private(set) var focus: GridCell?
    /// Where a selection with Shift starts.
    private var anchorRow: Int?
    private var editor: GridCellEditor?
    /// Widths that the user chose.
    private var customWidths: [Int: Double] = [:]
    /// The columns got their width before there were rows to measure.
    private var hasProvisionalWidths = false
    /// Number of rows for which the host was told that the end is near.
    private var reachedCount: Int?
    /// A cell to show as soon as the table has a size.
    private var pendingScroll: GridCell?
    /// True while the host, and not the user, changes the table.
    private var isUpdating = false

    init(input: GridInputs) {
        self.input = input
        super.init()
        table.controller = self
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked)
        container.gutter.onSelect = { [weak self] in self?.selectRow($0, modifiers: $1) }
        container.onLayout = { [weak self] in if let self, let cell = pendingScroll { scrollToVisible(cell) } }
        container.gutter.onSelectAll = { [weak self] in self?.table.selectAll(nil) }
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: container.scrollView.contentView)
        isUpdating = true
        rebuildColumns()
        updateGutter()
        isUpdating = false
        update(input)
    }

    func stop() { closeEditor() }

    // MARK: Updates from the host

    func update(_ new: GridInputs) {
        let old = input
        input = new
        isUpdating = true
        defer { isUpdating = false }

        if new.content.columns != old.content.columns {
            closeEditor()
            customWidths = [:]
            rebuildColumns()
        } else if new.content.loadID != old.content.loadID || !editorKeepsItsRow(since: old.content) {
            closeEditor()
        }
        table.setAccessibilityLabel(new.label)
        if table.numberOfRows != new.content.rows.count { table.noteNumberOfRowsChanged() }
        let isNewFormat = new.format != old.format
        if isNewFormat || hasProvisionalWidths && !new.content.rows.isEmpty { setInitialWidths() }
        if let layout = new.layout?.wrappedValue, layout != currentLayout { apply(layout) }
        if new.content.loadID != old.content.loadID {
            reachedCount = nil
            table.scrollRowToVisible(0)
        }
        showSort()
        applySelection()
        if isNewFormat || !new.content.isSame(as: old.content) {
            refreshVisibleCells()
            updateGutter()
        }
        Task { @MainActor [weak self] in self?.checkEnd() }
    }

    /// Rows that the host inserts or removes above the editor would send the edit to another row.
    private func editorKeepsItsRow(since old: GridContent) -> Bool {
        guard let row = editor?.cell.row else { return true }
        guard content.rows.indices.contains(row), old.rows.indices.contains(row) else { return false }
        return content.rows.count == old.rows.count || content.rows[row] == old.rows[row]
    }

    /// Cells compare what they show with what they have to show, and only the different ones draw again.
    private func refreshVisibleCells() {
        table.enumerateAvailableRowViews { rowView, row in
            guard row >= 0, row < content.rows.count else { return }
            (rowView as? GridRowView)?.status = content.rowStatus[row]
            for (position, column) in table.tableColumns.enumerated() {
                guard let column = column as? GridTableColumn, let cell = rowView.view(atColumn: position) as? GridCellView else { continue }
                cell.show(cellModel(GridCell(row: row, column: column.index)))
            }
        }
    }

    private func cellModel(_ cell: GridCell) -> GridCellView.Model {
        let status = content.rowStatus[cell.row]
        return GridCellView.Model(
            content: content.cellText(at: cell, in: input.format), columnName: content.columns[cell.column].name, isRightAligned: content.isRightAligned(cell),
            isEdited: status != .inserted && content.editedCells.contains(cell), isDeleted: status == .deleted, isFocused: focus == cell)
    }

    private func updateGutter() {
        let gutter = container.gutter
        gutter.firstRowNumber = content.firstRowNumber
        gutter.rowStatus = content.rowStatus
        container.gutterWidth = GridGutter.width(lastRowNumber: content.firstRowNumber + content.rows.count - 1)
        gutter.needsDisplay = true
    }

    @objc private func scrolled() {
        container.gutter.needsDisplay = true
        checkEnd()
    }

    private func checkEnd() {
        let count = content.rows.count
        guard input.actions.reachEnd != nil, count > 0, reachedCount != count, container.window != nil else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0, NSMaxRange(visible) >= count - 20 else { return }
        reachedCount = count
        // Scrolling can happen in the middle of an update of SwiftUI.
        Task { @MainActor [weak self] in self?.input.actions.reachEnd?() }
    }

    // MARK: Columns

    private func rebuildColumns() {
        for column in table.tableColumns { table.removeTableColumn(column) }
        for (index, column) in content.columns.enumerated() { table.addTableColumn(GridTableColumn(index: index, column: column)) }
        if let cell = focus, !content.columns.indices.contains(cell.column) { focus = nil }
        setInitialWidths()
        if let layout = input.layout?.wrappedValue { apply(layout) }
        table.reloadData()
    }

    private func setInitialWidths() {
        hasProvisionalWidths = content.rows.isEmpty
        for case let column as GridTableColumn in table.tableColumns where customWidths[column.index] == nil {
            column.width = min(max(contentWidth(of: column.index, rows: 0..<100), 56), 360)
        }
    }

    /// Width for the title and the longest of some rows.
    private func contentWidth(of column: Int, rows: Range<Int>) -> CGFloat {
        let texts = rows.clamped(to: content.rows.indices).map { content.cellText(at: GridCell(row: $0, column: column), in: input.format) }
        let longest = texts.max { $0.text.utf16.count < $1.text.utf16.count }
        return max(GridHeaderCell.width(for: content.columns[column]), longest.map(GridCellView.width) ?? 0)
    }

    private var currentLayout: GridLayout {
        let order = table.tableColumns.compactMap { ($0 as? GridTableColumn)?.index }
        return GridLayout(order: order == Array(order.indices) ? [] : order, widths: customWidths)
    }

    private func apply(_ layout: GridLayout) {
        let known = layout.order.filter(content.columns.indices.contains)
        let order = known.isEmpty ? Array(content.columns.indices) : known
        for (position, index) in order.enumerated() {
            guard let current = self.position(of: index), position < table.numberOfColumns, current != position else { continue }
            table.moveColumn(current, toColumn: position)
        }
        customWidths = layout.widths.filter { content.columns.indices.contains($0.key) && $0.value.isFinite }
        for case let column as GridTableColumn in table.tableColumns {
            if let width = customWidths[column.index] { column.width = min(max(width, column.minWidth), column.maxWidth) }
        }
    }

    /// Where a column is on screen.
    private func position(of column: Int) -> Int? { table.tableColumns.firstIndex { ($0 as? GridTableColumn)?.index == column } }
    func column(at position: Int) -> Int? {
        table.tableColumns.indices.contains(position) ? (table.tableColumns[position] as? GridTableColumn)?.index : nil
    }

    private func showSort() {
        for case let column as GridTableColumn in table.tableColumns {
            let index = input.sort.firstIndex { $0.column == content.columns[column.index].name }
            column.showSort(index.map { input.sort[$0] }, position: input.sort.count > 1 ? index.map { $0 + 1 } : nil)
        }
    }

    private func publishLayout() {
        guard !isUpdating, let layout = input.layout, layout.wrappedValue != currentLayout else { return }
        layout.wrappedValue = currentLayout
    }

    // MARK: Selection

    var selection: GridSelection {
        let rows = table.selectedRowIndexes
        return GridSelection(rows: rows, cell: focus.flatMap { rows.contains($0.row) ? $0 : nil })
    }

    private func applySelection() {
        let wanted = input.selection
        let rows = wanted.rows.filteredIndexSet(includeInteger: content.rows.indices.contains)
        let cell = wanted.cell.flatMap { rows.contains($0.row) && content.columns.indices.contains($0.column) ? $0 : nil }
        if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
        guard cell != focus else { return }
        setFocus(cell)
        anchorRow = cell?.row
        if let cell { scrollToVisible(cell) }
    }

    func publishSelection() {
        guard !isUpdating else { return }
        let selection = selection
        if input.selection != selection { input.selection = selection }
    }

    func setFocus(_ cell: GridCell?) {
        let old = focus
        guard cell != old else { return }
        focus = cell
        for changed in [old, cell].compactMap({ $0 }) { visibleView(of: changed)?.show(cellModel(changed)) }
        if let view = focusedView { NSAccessibility.post(element: view, notification: .focusedUIElementChanged) }
    }

    private func visibleView(of cell: GridCell) -> GridCellView? {
        guard content.rows.indices.contains(cell.row), content.columns.indices.contains(cell.column), let position = position(of: cell.column) else { return nil }
        return table.view(atColumn: position, row: cell.row, makeIfNecessary: false) as? GridCellView
    }

    /// What VoiceOver reads while the arrows move the focus.
    var focusedView: GridCellView? { focus.flatMap(visibleView) }

    private func scrollToVisible(_ cell: GridCell) {
        guard container.scrollView.contentSize.height > Metrics.rowHeight else { return pendingScroll = cell }
        pendingScroll = nil
        table.scrollRowToVisible(cell.row)
        if let position = position(of: cell.column) { table.scrollColumnToVisible(position) }
    }

    func move(to cell: GridCell, extending: Bool = false) {
        setFocus(cell)
        if extending {
            let anchor = anchorRow ?? cell.row
            table.selectRowIndexes(IndexSet(integersIn: min(anchor, cell.row)...max(anchor, cell.row)), byExtendingSelection: false)
        } else {
            anchorRow = cell.row
            table.selectRowIndexes([cell.row], byExtendingSelection: false)
        }
        scrollToVisible(cell)
        publishSelection()
    }

    func willSelect(row: Int, column position: Int) {
        guard row >= 0, let column = column(at: position) else { return }
        setFocus(GridCell(row: row, column: column))
    }

    /// ⌘-click can leave the clicked row out of the selection.
    func didSelectWithMouse() {
        if let cell = focus, !table.selectedRowIndexes.contains(cell.row) {
            setFocus(table.selectedRowIndexes.last.map { GridCell(row: $0, column: cell.column) })
        }
        if table.selectedRowIndexes.count <= 1 { anchorRow = focus?.row }
        publishSelection()
    }

    private func selectRow(_ row: Int, modifiers: NSEvent.ModifierFlags) {
        guard finishEditing() else { return }
        container.window?.makeFirstResponder(table)
        let column = focus?.column ?? column(at: 0) ?? 0
        if modifiers.contains(.command) {
            if table.isRowSelected(row) { table.deselectRow(row) } else { table.selectRowIndexes([row], byExtendingSelection: true) }
            setFocus(GridCell(row: row, column: column))
            didSelectWithMouse()
        } else {
            move(to: GridCell(row: row, column: column), extending: modifiers.contains(.shift))
        }
    }

    // MARK: Keys

    func handleKey(_ event: NSEvent) -> Bool {
        guard !content.rows.isEmpty, !content.columns.isEmpty, let key = event.specialKey else { return false }
        let modifiers = event.shortcutModifiers
        let isExtending = modifiers.contains(.shift), toEdge = modifiers.contains(.command)
        let page = max(table.rows(in: table.visibleRect).length - 1, 1)
        switch key {
        case .upArrow: step(rows: toEdge ? -content.rows.count : -1, isExtending: isExtending)
        case .downArrow: step(rows: toEdge ? content.rows.count : 1, isExtending: isExtending)
        case .leftArrow: step(columns: toEdge ? -table.numberOfColumns : -1)
        case .rightArrow: step(columns: toEdge ? table.numberOfColumns : 1)
        case .home: step(columns: -table.numberOfColumns)
        case .end: step(columns: table.numberOfColumns)
        case .pageUp: step(rows: -page, isExtending: isExtending)
        case .pageDown: step(rows: page, isExtending: isExtending)
        case .tab, .backTab: return stepToNextCell(isForward: key == .tab && !isExtending)
        case .carriageReturn, .enter, .f2: return focus.map(beginEditing) ?? false
        case .delete, .backspace, .deleteForward:
            guard canDelete, !table.selectedRowIndexes.isEmpty else { return false }
            deleteSelection()
        default: return false
        }
        return true
    }

    /// The first key only gives the focus to a cell.
    private func step(rows: Int = 0, columns: Int = 0, isExtending: Bool = false) {
        guard let cell = focus, let position = position(of: cell.column) else {
            let row = table.selectedRowIndexes.first ?? max(table.rows(in: table.visibleRect).location, 0)
            return move(to: GridCell(row: min(row, content.rows.count - 1), column: column(at: 0) ?? 0))
        }
        let row = min(max(cell.row + rows, 0), content.rows.count - 1)
        let next = min(max(position + columns, 0), table.numberOfColumns - 1)
        move(to: GridCell(row: row, column: column(at: next) ?? cell.column), extending: isExtending)
    }

    /// Returns false at the ends, so that Tab leaves the grid.
    private func stepToNextCell(isForward: Bool) -> Bool {
        guard let cell = focus, let next = cells(from: cell, isForward: isForward).first(where: { _ in true }) else { return false }
        move(to: next)
        return true
    }

    /// The cells after or before one, in reading order.
    private func cells(from cell: GridCell, isForward: Bool) -> some Sequence<GridCell> {
        let columns = table.tableColumns.compactMap { ($0 as? GridTableColumn)?.index }
        let step = isForward ? 1 : -1
        let start = cell.row * columns.count + (position(of: cell.column) ?? 0)
        let end = isForward ? content.rows.count * columns.count : -1
        return stride(from: start + step, to: end, by: step).lazy.map { GridCell(row: $0 / columns.count, column: columns[$0 % columns.count]) }
    }

    static func isSetNullShortcut(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers?.lowercased() == "n" && event.shortcutModifiers == [.command, .control]
    }

    func handleShortcut(_ event: NSEvent) -> Bool {
        guard Self.isSetNullShortcut(event), let cell = focus, canSetNull(cell) else { return false }
        commit(.null, to: cell)
        return true
    }

    // MARK: Editing

    func canEdit(_ cell: GridCell) -> Bool {
        input.actions.commit != nil && content.rows.indices.contains(cell.row) && content.columns[cell.column].isEditable && content.rowStatus[cell.row] != .deleted
            && (!content.columns[cell.column].isFixedInOldRows || content.rowStatus[cell.row] == .inserted)
    }

    func canSetNull(_ cell: GridCell) -> Bool { canEdit(cell) && content.columns[cell.column].isNullable }

    /// Returns false when the cell cannot be edited.
    func beginEditing(_ cell: GridCell) -> Bool {
        guard canEdit(cell), finishEditing(), let position = position(of: cell.column), container.window != nil else { return false }
        move(to: cell)
        let editor = GridCellEditor(cell: cell, value: content.value(at: cell), columnName: content.columns[cell.column].name)
        editor.onEnd = { [weak self] in self?.end($0) ?? true }
        table.addSubview(editor)
        editor.place(over: table.frameOfCell(atColumn: position, row: cell.row))
        self.editor = editor
        editor.focus()
        return true
    }

    /// Saves the edit in progress. Returns false when the value is not valid and the editor stays.
    func finishEditing() -> Bool { editor?.end(.commit) ?? true }

    private func end(_ ending: GridCellEditor.Ending) -> Bool {
        guard let editor else { return true }
        do {
            switch ending {
            case .cancel: break
            case .setNull:
                guard canSetNull(editor.cell) else {
                    editor.showError("This column does not accept NULL.")
                    return false
                }
                try input.actions.commit?(editor.cell, .null)
            case .commit, .commitAndNext, .commitAndPrevious:
                if editor.hasChanges { try input.actions.commit?(editor.cell, .text(editor.text)) }
            }
        } catch {
            editor.showError(error.localizedDescription)
            return false
        }
        closeEditor()
        if ending == .commitAndNext || ending == .commitAndPrevious {
            let next = cells(from: editor.cell, isForward: ending == .commitAndNext).prefix(10_000).first(where: { canEdit($0) })
            if let next { _ = beginEditing(next) }
        }
        return true
    }

    private func closeEditor() {
        guard let editor else { return }
        self.editor = nil
        let hadFocus = (container.window?.firstResponder as? NSView)?.isDescendant(of: editor) ?? false
        // Without an owner, losing the focus does not save again.
        editor.onEnd = nil
        if hadFocus { container.window?.makeFirstResponder(table) }
        editor.removeFromSuperview()
    }

    func commit(_ value: GridInput, to cell: GridCell) {
        do { try input.actions.commit?(cell, value) } catch {
            // There is no editor to show the message in, so open it.
            if beginEditing(cell) { editor?.showError(error.localizedDescription) }
        }
    }

    @objc private func doubleClicked() {
        guard table.clickedRow >= 0, let column = column(at: table.clickedColumn) else { return }
        _ = beginEditing(GridCell(row: table.clickedRow, column: column))
    }
}

// MARK: - Table

extension GridController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { content.rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn as? GridTableColumn, content.columns.indices.contains(column.index) else { return nil }
        let view = tableView.makeView(withIdentifier: GridCellView.identifier, owner: nil) as? GridCellView ?? GridCellView()
        view.show(cellModel(GridCell(row: row, column: column.index)))
        return view
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("row")
        let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? GridRowView ?? GridRowView()
        view.identifier = identifier
        view.status = content.rowStatus[row]
        view.onEmphasisChange = { [weak gutter = container.gutter] in gutter?.needsDisplay = true }
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        container.gutter.needsDisplay = true
        publishSelection()
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let sort = input.actions.sort, let column = tableColumn as? GridTableColumn, finishEditing() else { return }
        let isAdditive = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        sort(input.sort.toggling(content.columns[column.index].name, isAdditive: isAdditive))
    }

    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn position: Int) -> CGFloat {
        guard let column = column(at: position) else { return 100 }
        let visible = Range(tableView.rows(in: tableView.visibleRect)) ?? 0..<0
        return max(contentWidth(of: column, rows: visible), contentWidth(of: column, rows: 0..<100))
    }

    func tableViewColumnDidMove(_ notification: Notification) { columnsChanged() }

    func tableViewColumnDidResize(_ notification: Notification) {
        if !isUpdating, let column = notification.userInfo?["NSTableColumn"] as? GridTableColumn { customWidths[column.index] = column.width }
        columnsChanged()
    }

    private func columnsChanged() {
        if let editor, let position = position(of: editor.cell.column) { editor.place(over: table.frameOfCell(atColumn: position, row: editor.cell.row)) }
        publishLayout()
    }
}
