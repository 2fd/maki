import SwiftUI

/// Everything a menu, a button or a shortcut can do in a workspace window (WIN-8). Ask `WorkspaceModel.canPerform` to know if
/// it is available.
public enum WorkspaceCommand: Sendable, Hashable {
    case newQuery, reopenQuery, openQuickly, switchDatabase
    /// Of the database of the window (DMP-1).
    case dump, restore
    case run, runAll, previousResult, nextResult
    case saveChanges, saveQueryAs, discardChanges, export
    case copy(CopyFormat)
    case addRow, edit, duplicateRows, deleteRows, restoreRows, filterByValue
    case renameKey, setExpiration, deleteKey
    case showData, showDocuments, showStructure, showStatistics, toggleFilters, toggleInspector
    case refresh, stop, reconnect
    /// Only where a count costs money. The others do it by themselves (D1-4).
    case countRows
    case firstPage, previousPage, nextPage, lastPage
    case closeTab, previousTab, nextTab
    /// From 0.
    case selectTab(Int)

    public var title: String {
        switch self {
        case .newQuery: "New query"
        case .reopenQuery: "Reopen closed query"
        case .openQuickly: "Open quickly…"
        case .switchDatabase: "Switch database…"
        case .dump: "Dump…"
        case .restore: "Restore…"
        case .run: "Run statement"
        case .runAll: "Run all"
        case .previousResult: "Previous result"
        case .nextResult: "Next result"
        case .saveChanges: "Save changes…"
        case .saveQueryAs: "Save query as…"
        case .discardChanges: "Discard changes"
        case .export: "Export…"
        case .copy(let format): "Copy as \(format.title)"
        case .addRow: "Add row"
        case .edit: "Edit…"
        case .duplicateRows: "Duplicate rows"
        case .deleteRows: "Delete rows"
        case .restoreRows: "Restore rows"
        case .filterByValue: "Filter by this value"
        case .renameKey: "Rename key…"
        case .setExpiration: "Set expiration…"
        case .deleteKey: "Delete key…"
        case .showData: "Show data"
        case .showDocuments: "Show as JSON"
        case .showStructure: "Show structure"
        case .showStatistics: "Server statistics"
        case .toggleFilters: "Filters"
        case .toggleInspector: "Inspector"
        case .refresh: "Refresh"
        case .stop: "Stop"
        case .reconnect: "Reconnect"
        case .countRows: "Count rows"
        case .firstPage: "First page"
        case .previousPage: "Previous page"
        case .nextPage: "Next page"
        case .lastPage: "Last page"
        case .closeTab: "Close tab"
        case .previousTab: "Previous tab"
        case .nextTab: "Next tab"
        case .selectTab(let index): "Tab \(index + 1)"
        }
    }

    public var symbol: String {
        switch self {
        case .newQuery: "square.and.pencil"
        case .reopenQuery: "arrow.uturn.backward.square"
        case .openQuickly: "magnifyingglass"
        case .switchDatabase: "cylinder"
        case .dump: "arrow.down.document"
        case .restore: "arrow.up.document"
        case .run: "play.fill"
        case .runAll: "forward.fill"
        case .previousResult: "arrow.backward.square"
        case .nextResult: "arrow.forward.square"
        case .saveChanges: "square.and.arrow.down"
        case .saveQueryAs: "square.and.arrow.down.on.square"
        case .discardChanges: "arrow.uturn.backward"
        case .export: "square.and.arrow.up"
        case .copy: "document.on.document"
        case .addRow: "plus"
        case .edit: "pencil"
        case .duplicateRows: "plus.square.on.square"
        case .deleteRows: "trash"
        case .restoreRows: "arrow.uturn.backward"
        case .filterByValue, .toggleFilters: "line.3.horizontal.decrease"
        case .renameKey: "character.cursor.ibeam"
        case .setExpiration: "clock"
        case .deleteKey: "trash"
        case .showData: "tablecells"
        case .showDocuments: "curlybraces"
        case .showStructure: "list.bullet.rectangle"
        case .showStatistics: "chart.bar"
        case .toggleInspector: "sidebar.trailing"
        case .refresh: "arrow.clockwise"
        case .stop: "stop.fill"
        case .reconnect: "bolt.horizontal"
        case .countRows: "number"
        case .firstPage: "chevron.backward.to.line"
        case .previousPage: "chevron.backward"
        case .nextPage: "chevron.forward"
        case .lastPage: "chevron.forward.to.line"
        case .closeTab: "xmark"
        case .previousTab: "arrow.backward"
        case .nextTab: "arrow.forward"
        case .selectTab: "macwindow"
        }
    }

    public var shortcut: KeyboardShortcut? {
        switch self {
        case .newQuery: KeyboardShortcut("t")
        case .reopenQuery: KeyboardShortcut("t", modifiers: [.command, .shift])
        case .openQuickly: KeyboardShortcut("o", modifiers: [.command, .shift])
        case .switchDatabase: KeyboardShortcut("k")
        case .run: KeyboardShortcut(.return)
        case .runAll: KeyboardShortcut(.return, modifiers: [.command, .shift])
        case .previousResult: KeyboardShortcut("[", modifiers: [.command, .option])
        case .nextResult: KeyboardShortcut("]", modifiers: [.command, .option])
        case .saveChanges: KeyboardShortcut("s")
        case .saveQueryAs: KeyboardShortcut("s", modifiers: [.command, .shift])
        case .export: KeyboardShortcut("e", modifiers: [.command, .shift])
        case .addRow: KeyboardShortcut("n", modifiers: [.command, .option])
        case .edit: KeyboardShortcut("e", modifiers: [.command, .option])
        case .duplicateRows: KeyboardShortcut("d")
        case .deleteRows: KeyboardShortcut(.delete)
        case .showData: KeyboardShortcut("1", modifiers: [.command, .option])
        case .showStructure: KeyboardShortcut("2", modifiers: [.command, .option])
        case .showDocuments: KeyboardShortcut("3", modifiers: [.command, .option])
        // ⌘F and ⌥⌘F belong to the query editor.
        case .toggleFilters: KeyboardShortcut("f", modifiers: [.command, .shift])
        case .toggleInspector: KeyboardShortcut("i", modifiers: [.command, .option])
        case .refresh: KeyboardShortcut("r")
        case .stop: KeyboardShortcut(".")
        case .previousPage: KeyboardShortcut(.leftArrow, modifiers: [.command, .option])
        case .nextPage: KeyboardShortcut(.rightArrow, modifiers: [.command, .option])
        case .closeTab: KeyboardShortcut("w")
        case .previousTab: KeyboardShortcut("[", modifiers: [.command, .shift])
        case .nextTab: KeyboardShortcut("]", modifiers: [.command, .shift])
        case .selectTab(let index) where index < 9: KeyboardShortcut(KeyEquivalent(Character(String(index + 1))))
        case .dump, .restore, .discardChanges, .copy, .restoreRows, .filterByValue, .renameKey, .setExpiration, .deleteKey, .showStatistics, .reconnect, .countRows, .firstPage, .lastPage, .selectTab: nil
        }
    }

    /// An open cell editor has to save its value first; if it cannot, the command does not run.
    var needsClosedEditor: Bool {
        switch self {
        case .stop, .toggleInspector, .toggleFilters, .discardChanges, .reconnect, .openQuickly, .switchDatabase: false
        default: true
        }
    }
}

extension FocusedValues {
    /// The workspace of the window in front, for the menu bar.
    @Entry public var workspace: WorkspaceModel?
}
