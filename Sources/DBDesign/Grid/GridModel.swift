import DBCore
import struct DBCore.SortOrder
import Foundation

public struct GridColumn: Sendable, Hashable {
    /// Two columns of a query can have the same name, so the grid refers to columns by position.
    public var name: String
    public var typeName: String
    public var kind: ValueKind
    public var isPrimaryKey: Bool
    public var isNullable: Bool
    public var isEditable: Bool
    /// Its value can only be written in a row that is not saved yet.
    public var isFixedInOldRows = false

    public init(name: String, typeName: String = "", kind: ValueKind = .other, isPrimaryKey: Bool = false, isNullable: Bool = true, isEditable: Bool = false) {
        self.name = name
        self.typeName = typeName
        self.kind = kind
        self.isPrimaryKey = isPrimaryKey
        self.isNullable = isNullable
        self.isEditable = isEditable
    }

    /// A read-only column of a query result.
    public init(_ column: ResultColumn) { self.init(name: column.name, typeName: column.typeName, kind: column.kind) }

    public init(_ column: ColumnInfo, isEditable: Bool, isFixedInOldRows: Bool = false) {
        self.init(name: column.name, typeName: column.typeName, kind: column.kind, isPrimaryKey: column.isPrimaryKey,
                  isNullable: column.isNullable, isEditable: isEditable)
        self.isFixedInOldRows = isFixedInOldRows
    }
}

/// A cell by position in `GridContent`, whatever the order of the columns on screen.
public struct GridCell: Sendable, Hashable {
    public var row: Int
    public var column: Int
    public init(row: Int, column: Int) { self.row = row; self.column = column }
}

/// A change that waits to be saved (DAT-4).
public enum GridRowStatus: Sendable, Hashable { case inserted, edited, deleted }

/// Everything the grid shows. Rows are shared, not copied: passing 100,000 of them is cheap.
public struct GridContent: Sendable {
    /// Identifies one load of the data. When it changes, the grid drops an edit in progress and goes back to the top.
    /// Keep it while the user edits the same rows or more rows are added at the end.
    public var loadID: Int
    public var columns: [GridColumn]
    /// Missing values at the end of a row are shown as blank cells.
    public var rows: [ResultRow]
    public var rowStatus: [Int: GridRowStatus]
    /// In an inserted row, a NULL that is not here shows `DEFAULT`: the server will choose the value.
    public var editedCells: Set<GridCell>
    /// Number of the first row, for pages after the first.
    public var firstRowNumber: Int

    public init(loadID: Int, columns: [GridColumn], rows: [ResultRow], rowStatus: [Int: GridRowStatus] = [:], editedCells: Set<GridCell> = [], firstRowNumber: Int = 1) {
        self.loadID = loadID
        self.columns = columns
        self.rows = rows
        self.rowStatus = rowStatus
        self.editedCells = editedCells
        self.firstRowNumber = firstRowNumber
    }

    /// `nil` outside the data.
    public func value(at cell: GridCell) -> DBValue? {
        guard rows.indices.contains(cell.row), rows[cell.row].indices.contains(cell.column), columns.indices.contains(cell.column) else { return nil }
        return rows[cell.row][cell.column]
    }
}

public struct GridSelection: Sendable, Hashable {
    public var rows: IndexSet
    /// The cell with the keyboard focus. Its row is one of `rows`.
    public var cell: GridCell?
    public init(rows: IndexSet = [], cell: GridCell? = nil) { self.rows = rows; self.cell = cell }
}

/// Order and width of the columns, to restore them when a tab comes back.
public struct GridLayout: Sendable, Hashable {
    /// Positions of the columns from left to right. Empty for the original order.
    public var order: [Int]
    /// Only the columns whose width the user changed.
    public var widths: [Int: Double]
    public init(order: [Int] = [], widths: [Int: Double] = [:]) { self.order = order; self.widths = widths }
}

/// What the user typed. Empty text and NULL are different things.
public enum GridInput: Sendable, Hashable {
    case text(String)
    case null
}

/// An item that the host adds to the context menu.
public struct GridMenuItem {
    public var title: String
    public var symbol: String?
    /// The items of a submenu; then `action` is not used.
    public var children: [GridMenuItem]
    public var action: @MainActor () -> Void
    var isSeparator = false

    public init(_ title: String, symbol: String? = nil, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.symbol = symbol
        self.action = action
        children = []
    }

    public init(_ title: String, symbol: String? = nil, children: [GridMenuItem]) {
        self.title = title
        self.symbol = symbol
        self.children = children
        action = {}
    }

    public static var separator: GridMenuItem {
        var item = GridMenuItem("") {}
        item.isSeparator = true
        return item
    }
}

/// What the host does for the grid. Without a closure, the grid does not offer that action.
public struct GridActions {
    /// The new order after a click on a header: ascending, descending, none. With Shift, the column is added to the others.
    public var sort: (@MainActor ([SortOrder]) -> Void)?
    /// Saves an edit in the pending changes. An error keeps the editor open and shows its message.
    public var commit: (@MainActor (GridCell, GridInput) throws -> Void)?
    /// The Delete key.
    public var deleteRows: (@MainActor (IndexSet) -> Void)?
    /// Replaces ⌘C, which copies the focused cell, or all the selected rows as TSV when there are several.
    public var copy: (@MainActor (GridSelection) -> Void)?
    /// Items after the ones of the grid in the context menu.
    public var menu: (@MainActor (GridSelection) -> [GridMenuItem])?
    /// The last rows are about to appear. Called once for each number of rows.
    public var reachEnd: (@MainActor () -> Void)?

    public init(sort: (@MainActor ([SortOrder]) -> Void)? = nil, commit: (@MainActor (GridCell, GridInput) throws -> Void)? = nil,
                deleteRows: (@MainActor (IndexSet) -> Void)? = nil, copy: (@MainActor (GridSelection) -> Void)? = nil,
                menu: (@MainActor (GridSelection) -> [GridMenuItem])? = nil, reachEnd: (@MainActor () -> Void)? = nil) {
        self.sort = sort
        self.commit = commit
        self.deleteRows = deleteRows
        self.copy = copy
        self.menu = menu
        self.reachEnd = reachEnd
    }
}

extension [SortOrder] {
    /// The order after a click on the header of `column`.
    func toggling(_ column: String, isAdditive: Bool) -> [SortOrder] {
        let current = first { $0.column == column }
        let next: SortOrder? = switch current?.ascending {
        case nil: SortOrder(column: column)
        case true?: SortOrder(column: column, ascending: false)
        case false?: nil
        }
        guard isAdditive else { return next.map { [$0] } ?? [] }
        guard let next else { return filter { $0.column != column } }
        return current == nil ? self + [next] : map { $0.column == column ? next : $0 }
    }
}
