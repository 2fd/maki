import DBCore
import DBDesign
import DBLanguage
import Foundation

/// The rows of one page and the changes that wait to be saved (DAT-4). It is a value, so undo is to go back to an older copy.
///
/// Rows are numbered as the grid shows them: first the loaded ones, which never move, and then the new ones.
struct StagedRows: Sendable {
    /// As they came from the server.
    let loaded: [ResultRow]
    /// One for each value of a row.
    let columns: [ColumnInfo]
    /// Names of the columns that tell one row from another (DAT-5).
    let identity: [String]
    /// For MongoDB: the whole document of each loaded row, as Extended JSON.
    let documents: [String]?

    /// New values by row and column.
    private var updates: [Int: [Int: DBValue]] = [:]
    /// Documents that take the place of the loaded ones. Their cells are also in `updates`.
    private var replacements: [Int: String] = [:]
    private var deletions: Set<Int> = []
    private var insertions: [NewRow] = []

    private struct NewRow {
        /// Only the values that the user gave: the server chooses the others.
        var values: [Int: DBValue]
        var document: String?
    }

    init(loaded: [ResultRow] = [], columns: [ColumnInfo] = [], identity: [String] = [], documents: [String]? = nil) {
        self.loaded = loaded
        self.columns = columns
        self.identity = identity
        self.documents = documents
    }

    struct Summary: Equatable, Sendable {
        var inserted = 0, updated = 0, deleted = 0
        var total: Int { inserted + updated + deleted }
    }

    var summary: Summary { Summary(inserted: insertions.count, updated: changedRows.subtracting(deletions).count, deleted: deletions.count) }
    var isEmpty: Bool { updates.isEmpty && replacements.isEmpty && deletions.isEmpty && insertions.isEmpty }
    var rowCount: Int { loaded.count + insertions.count }
    /// A field without a column changes the document, and none of its cells.
    private var changedRows: Set<Int> { Set(updates.keys).union(replacements.keys) }

    /// Without any change.
    var original: StagedRows { StagedRows(loaded: loaded, columns: columns, identity: identity, documents: documents) }

    /// How the rows look once the server has the changes, until it is asked for them.
    var saved: StagedRows {
        let kept = (0..<rowCount).filter { !deletions.contains($0) }
        return StagedRows(loaded: kept.map(shownRow), columns: columns, identity: identity, documents: documents == nil ? nil : kept.map { document($0) ?? "{}" })
    }

    // MARK: Changes

    /// Writing back the original value removes the change.
    mutating func set(_ value: DBValue, at cell: GridCell) {
        guard columns.indices.contains(cell.column) else { return }
        if let new = insertionIndex(cell.row) {
            insertions[new].values[cell.column] = value
        } else if loaded.indices.contains(cell.row), !deletions.contains(cell.row) {
            let isOriginal = loadedValue(at: cell).isNull == value.isNull && loadedValue(at: cell).displayText == value.displayText
            updates[cell.row, default: [:]][cell.column] = isOriginal ? nil : value
            if updates[cell.row]?.isEmpty == true { updates[cell.row] = nil }
        }
    }

    /// Back to the original value, or to the one that the server chooses for a new row.
    mutating func revert(_ cell: GridCell) {
        if let new = insertionIndex(cell.row) {
            insertions[new].values[cell.column] = nil
        } else {
            updates[cell.row]?[cell.column] = nil
            if updates[cell.row]?.isEmpty == true { updates[cell.row] = nil }
        }
    }

    /// Adds a row at the end and returns its number.
    @discardableResult
    mutating func insert(_ values: [Int: DBValue] = [:]) -> Int {
        insertions.append(NewRow(values: values))
        return rowCount - 1
    }

    /// Adds a copy at the end. Columns that the server fills in, such as an identity, are left to it.
    mutating func duplicate(_ row: Int) -> Int? {
        guard (0..<rowCount).contains(row) else { return nil }
        if holdsDocuments {
            guard var copy = document(row).flatMap({ try? MongoDocument(extendedJSON: $0) }) else { return nil }
            copy["_id"] = nil
            return insert(copy)
        }
        if let new = insertionIndex(row) { return insert(insertions[new].values) }
        let values = shownRow(row)
        return insert(Dictionary(uniqueKeysWithValues: columns.indices.filter { !columns[$0].isGenerated && $0 < values.count }.map { ($0, values[$0]) }))
    }

    /// Marks loaded rows to delete, and removes new ones.
    mutating func delete(_ rows: IndexSet) {
        for row in rows.reversed() {
            if let new = insertionIndex(row) {
                insertions.remove(at: new)
            } else if loaded.indices.contains(row) {
                deletions.insert(row)
            }
        }
    }

    mutating func restore(_ rows: IndexSet) { deletions.subtract(rows) }

    // MARK: Documents (DOC-3)

    var holdsDocuments: Bool { documents != nil }

    /// The document of a row with its changes, as Extended JSON.
    func document(_ row: Int) -> String? {
        if let new = insertionIndex(row) { return insertions[new].document }
        return replacements[row] ?? loadedDocument(row)
    }

    private func loadedDocument(_ row: Int) -> String? { documents.flatMap { $0.indices.contains(row) ? $0[row] : nil } }

    /// Writing back the same document removes the change.
    mutating func replace(_ row: Int, with document: MongoDocument) {
        if let new = insertionIndex(row) {
            insertions[new] = newRow(document)
        } else if !deletions.contains(row), let original = loadedDocument(row) {
            // The text and not the cells: the number 5 can be an int or a long, and those are different documents.
            let old = try? MongoDocument(extendedJSON: original), isOriginal = old?.editableJSON == document.editableJSON
            replacements[row] = isOriginal ? nil : document.editableJSON
            updates[row] = nil
            guard !isOriginal else { return }
            // A field that is still the same keeps the cell that the driver made.
            for (column, value) in document.cells(for: columns).enumerated() where old?[columns[column].name] != document[columns[column].name] {
                set(value, at: GridCell(row: row, column: column))
            }
        }
    }

    /// Adds a document at the end and returns its number.
    @discardableResult
    mutating func insert(_ document: MongoDocument) -> Int {
        insertions.append(newRow(document))
        return rowCount - 1
    }

    private func newRow(_ document: MongoDocument) -> NewRow {
        let given = document.cells(for: columns).enumerated().filter { !$0.element.isNull }
        return NewRow(values: Dictionary(uniqueKeysWithValues: given.map { ($0.offset, $0.element) }), document: document.editableJSON)
    }

    // MARK: What the grid shows

    var shownRows: [ResultRow] {
        guard !isEmpty else { return loaded }
        var rows = loaded
        for row in updates.keys { rows[row] = shownRow(row) }
        return rows + insertions.indices.map { shownRow(loaded.count + $0) }
    }

    func shownRow(_ row: Int) -> ResultRow {
        if let new = insertionIndex(row) { return columns.indices.map { insertions[new].values[$0] ?? .null } }
        guard loaded.indices.contains(row) else { return [] }
        var values = loaded[row]
        for (column, value) in updates[row] ?? [:] where values.indices.contains(column) { values[column] = value }
        return values
    }

    func status(of row: Int) -> GridRowStatus? {
        insertionIndex(row) != nil ? .inserted : deletions.contains(row) ? .deleted : updates[row] != nil || replacements[row] != nil ? .edited : nil
    }

    /// True for a value that the user gave.
    func isEdited(_ cell: GridCell) -> Bool {
        if let new = insertionIndex(cell.row) { return insertions[new].values[cell.column] != nil }
        return updates[cell.row]?[cell.column] != nil
    }

    var rowStatus: [Int: GridRowStatus] {
        let changed = Array(changedRows) + deletions + insertions.indices.map { loaded.count + $0 }
        return Dictionary(changed.compactMap { row in status(of: row).map { (row, $0) } }) { first, _ in first }
    }

    var editedCells: Set<GridCell> {
        let new = insertions.enumerated().map { (loaded.count + $0, $1.values) }
        return Set((updates.map { ($0, $1) } + new).flatMap { row, values in values.keys.map { GridCell(row: row, column: $0) } })
    }

    // MARK: Newer rows

    /// The same changes over rows that were loaded again. `nil` if one of the changed rows is not there.
    func rebased(onto new: StagedRows) -> StagedRows? {
        guard !isEmpty else { return new }
        guard columns.map(\.name) == new.columns.map(\.name) else { return nil }
        let positions = new.positions
        var result = new
        for row in changedRows {
            guard let target = positions[identity(of: row)] else { return nil }
            for (column, value) in updates[row] ?? [:] { result.set(value, at: GridCell(row: target, column: column)) }
            result.replacements[target] = replacements[row]
        }
        for row in deletions {
            guard let target = positions[identity(of: row)] else { return nil }
            result.deletions.insert(target)
        }
        result.insertions = insertions
        return result
    }

    /// Where a row is among newer ones.
    func row(like row: Int, in new: StagedRows) -> Int? {
        if let index = insertionIndex(row) { return new.insertions.indices.contains(index) ? new.loaded.count + index : nil }
        return isIdentified(row) ? new.positions[identity(of: row)] : nil
    }

    private var positions: [[String: DBValue]: Int] {
        identity.isEmpty ? [:] : Dictionary(loaded.indices.map { (identity(of: $0), $0) }) { first, _ in first }
    }

    /// False for a row that was just saved, until the server says its key, and for one whose key is only known by its first digits. A change to it could
    /// not be saved.
    func isIdentified(_ row: Int) -> Bool {
        if insertionIndex(row) != nil { return true }
        let identity = identity(of: row)
        return !identity.isEmpty && !identity.values.contains { $0.isNull || $0.isApproximate }
    }

    // MARK: What the server gets

    /// Deletes go first and inserts last, so that a new row can take the key of a deleted one.
    var changes: [RowChange] {
        let deleted = deletions.sorted().map { RowChange.delete(identity: serverIdentity(of: $0)) }
        let changed = changedRows.subtracting(deletions).sorted().map { row in
            replacements[row].map { RowChange.replaceDocument(identity: serverIdentity(of: row), json: $0) } ?? .update(identity: serverIdentity(of: row), values: named(updates[row] ?? [:]))
        }
        let inserted = insertions.map { row in row.document.map { RowChange.insertDocument(json: $0) } ?? .insert(values: named(row.values)) }
        return deleted + changed + inserted
    }

    /// The original values: the key itself may be among the changes.
    func identity(of row: Int) -> [String: DBValue] {
        guard loaded.indices.contains(row) else { return [:] }
        return named(Dictionary(uniqueKeysWithValues: columns.indices.filter { identity.contains(columns[$0].name) }
            .map { ($0, loadedValue(at: GridCell(row: row, column: $0))) }))
    }

    /// The cell of an `_id` does not say its type, so what the server gets comes from the document.
    private func serverIdentity(of row: Int) -> [String: DBValue] {
        guard let text = loadedDocument(row), let id = (try? MongoDocument(extendedJSON: text))?["_id"] else { return identity(of: row) }
        return ["_id": .json(id.extendedJSON(.editable))]
    }

    private func named(_ values: [Int: DBValue]) -> [String: DBValue] {
        Dictionary(values.filter { columns.indices.contains($0.key) }.map { (columns[$0].name, $1) }) { first, _ in first }
    }

    private func loadedValue(at cell: GridCell) -> DBValue {
        guard loaded.indices.contains(cell.row), loaded[cell.row].indices.contains(cell.column) else { return .null }
        return loaded[cell.row][cell.column]
    }

    private func insertionIndex(_ row: Int) -> Int? {
        let index = row - loaded.count
        return insertions.indices.contains(index) ? index : nil
    }
}
