import AppKit
import DBCore

/// Commands that the menus and the keyboard share.
extension GridController {
    func copySelection() {
        if let copy = input.actions.copy { return copy(selection) }
        guard let text = content.copiedText(for: selection) else { return }
        NSPasteboard.general.copy(text)
    }

    var canDelete: Bool { input.actions.deleteRows != nil }

    func deleteSelection() { input.actions.deleteRows?(table.selectedRowIndexes) }

    /// The menu acts on the selection, so a click outside it selects the row first.
    func menu(row: Int, column position: Int) -> NSMenu? {
        guard row >= 0, let column = column(at: position) else { return nil }
        let cell = GridCell(row: row, column: column)
        if table.selectedRowIndexes.contains(row) {
            setFocus(cell)
            publishSelection()
        } else {
            move(to: cell)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem("Copy", symbol: "document.on.document", key: "c") { [weak self] in self?.copySelection() })
        if canEdit(cell) {
            menu.addItem(ClosureMenuItem("Edit value", symbol: "pencil", key: "\r", modifiers: []) { [weak self] in _ = self?.beginEditing(cell) })
        }
        if canSetNull(cell) {
            let item = ClosureMenuItem("Set to NULL", symbol: "circle.slash", key: "n", modifiers: [.command, .control]) { [weak self] in self?.commit(.null, to: cell) }
            menu.addItem(item)
        }
        if canEdit(cell), [.text, .other].contains(content.columns[column].kind) {
            menu.addItem(ClosureMenuItem("Set to empty text", symbol: "character.cursor.ibeam") { [weak self] in self?.commit(.text(""), to: cell) })
        }
        let extra = input.actions.menu?(selection) ?? []
        if !extra.isEmpty { menu.addItem(.separator()) }
        for item in extra { menu.addItem(ClosureMenuItem.make(item)) }
        return menu
    }
}
