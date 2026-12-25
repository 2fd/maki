import DBCore
import DBDesign
import DBLanguage
import Foundation

/// Edits from the grid, the inspector and the menus (DAT-4).
extension TableTabModel {
    /// Takes what the user typed. Throws a message for the user when it is not a value of that column.
    func commit(_ input: GridInput, to cell: GridCell) throws {
        guard canEditCells, staged.columns.indices.contains(cell.column) else { throw DBError.unsupported(editBlocker?.explanation ?? "This row cannot be edited.") }
        guard staged.isIdentified(cell.row) else {
            throw DBError.unsupported(hasRoundedKey(cell.row) ? "The key of this row is not exact. \(DBValue.approximateExplanation) An edit could not find it: use an UPDATE in a query."
                : "The key of this row is not known yet. Refresh the table to edit it.")
        }
        let column = staged.columns[cell.column]
        guard canEdit(column.name, in: cell.row) else { throw DBError.unsupported("The server does not let this user change “\(column.name)”.") }
        let value: DBValue
        switch input {
        case .text(let text):
            guard let dialect = SQLDialect(engine: context.connection.engine) else { throw DBError.unsupported("The values of this connection are changed as documents.") }
            value = try ValueParser.parse(text, for: column, dialect: dialect)
        case .null:
            guard column.isNullable else { throw DBError.syntax(message: "“\(column.name)” does not accept NULL.", position: nil) }
            value = .null
        }
        stage("Edit \(column.name)") { $0.set(value, at: cell) }
    }

    private func hasRoundedKey(_ row: Int) -> Bool { staged.identity(of: row).values.contains(where: \.isApproximate) }

    func revert(_ cell: GridCell) {
        guard staged.isEdited(cell) else { return }
        drafts.discard(cell.column)
        stage("Revert \(staged.columns[cell.column].name)") { $0.revert(cell) }
    }

    func addRow() {
        var row = 0
        stage("Add row") { row = $0.insert() }
        focus(row)
    }

    func duplicateRows() {
        let rows = selection.rows
        guard !rows.contains(where: { $0 < staged.rowCount && staged.shownRow($0).contains(where: \.isApproximate) }) else {
            return alert = Failure("A copy would not be the same", detail: "\(DBValue.approximateExplanation) Copy the row with an INSERT in a query.")
        }
        var copies: [Int] = []
        stage(rows.count == 1 ? "Duplicate \(rowNoun.singular)" : "Duplicate \(rows.count) \(rowNoun.plural)") { staged in copies = rows.compactMap { staged.duplicate($0) } }
        if let first = copies.first, let last = copies.last { select(GridSelection(rows: IndexSet(first...last), cell: GridCell(row: first, column: firstWritableColumn))) }
    }

    func deleteRows(_ rows: IndexSet) {
        let rows = rows.filteredIndexSet { staged.isIdentified($0) && canDelete($0) }
        guard isEditable, rows.contains(where: { staged.status(of: $0) != .deleted }) else { return }
        drafts.reset()
        stage(rows.count == 1 ? "Delete \(rowNoun.singular)" : "Delete \(rows.count) \(rowNoun.plural)") { $0.delete(rows) }
    }

    func restoreRows() {
        let rows = selection.rows
        stage(rows.count == 1 ? "Restore \(rowNoun.singular)" : "Restore \(rowNoun.plural)") { $0.restore(rows) }
    }

    private func focus(_ row: Int) { select(GridSelection(rows: [row], cell: GridCell(row: row, column: firstWritableColumn))) }

    /// Where the user starts to fill in a new row: the identity is up to the server.
    private var firstWritableColumn: Int { staged.columns.firstIndex { !$0.isGenerated } ?? 0 }

    // MARK: Copy and filter

    /// The rows as they are on screen, with the changes that wait.
    var selectedResult: ResultSet {
        let rows = selection.rows.filter { $0 < staged.rowCount }
        let documents = staged.holdsDocuments ? rows.map { staged.document($0) ?? "{}" } : nil
        return ResultSet(columns: page?.result.columns ?? [], rows: rows.map(staged.shownRow), documents: documents)
    }

    /// For a file, which cannot show that a row is about to be deleted.
    private var exportedSelection: ResultSet {
        let rows = selection.rows.filter { $0 < staged.rowCount && staged.status(of: $0) != .deleted }
        return ResultSet(columns: page?.result.columns ?? [], rows: rows.map(staged.shownRow), documents: staged.holdsDocuments ? rows.map { staged.document($0) ?? "{}" } : nil)
    }

    /// All the documents on screen, with the changes that wait.
    var shownDocuments: [String] { content.rows.indices.map { staged.document($0) ?? "{}" } }
    var rowNoun: (singular: String, plural: String) { holdsDocuments ? ("document", "documents") : ("row", "rows") }

    func copyRows(as format: CopyFormat) {
        do { try context.copy(selectedResult, as: format, layout: layout, table: object) } catch { alert = Failure(error) }
    }

    func filterByFocusedValue() {
        guard let cell = focusedCell, let value = content.value(at: cell) else { return }
        guard !value.isApproximate else { return alert = Failure("This value cannot be a filter", detail: "\(DBValue.approximateExplanation) A filter would find nothing, or another row.") }
        let column = content.columns[cell.column].name
        filter.match(value, column: column)
        // The bytes alone do not say which kind of binary value they are, and the server compares that too.
        if case .bytes(let data) = value, holdsDocuments, case .binary(_, let subtype)? = document(in: cell.row)?[column], let last = filter.conditions.indices.last {
            filter.conditions[last].value = "BinData(\(subtype), \"\(data.base64EncodedString())\")"
        }
        isFilterBarVisible = true
        applyFilter()
    }

    func toggleFilterBar() {
        isFilterBarVisible.toggle()
        if isFilterBarVisible, filter == FilterDraft() { filter.addCondition(column: filterColumns.first?.name ?? "") }
    }

    /// Columns that a filter can use.
    var filterColumns: [ColumnInfo] { structure.value?.columns ?? staged.columns }

    func makeExport() -> ExportModel? {
        guard let page else { return nil }
        let rows = staged.saved
        return ExportModel(
            table: object, page: ResultSet(columns: page.result.columns, rows: rows.loaded, isTruncated: page.result.isTruncated, documents: rows.documents), selection: exportedSelection,
            request: page.request, total: total, hasUnsavedChanges: !staged.isEmpty, key: structure.value?.identityColumns ?? [], database: database, context: context
        ) { [weak self] in self?.export = nil }
    }

    // MARK: Inspector

    /// `nil` unless exactly one row is selected.
    var inspectedRow: InspectedRow? {
        guard selection.rows.count == 1, let row = selection.rows.first, row < staged.rowCount else { return nil }
        let values = staged.shownRow(row), status = staged.status(of: row)
        // Editing it is refused, so it must not look as if it could be done.
        let isWritable = canEditCells && status != .deleted && !hasRoundedKey(row)
        let known = Set((structure.value?.columns ?? []).map(\.name))
        let document = document(in: row)
        let fields = staged.columns.enumerated().map { index, column in
            let cell = GridCell(row: row, column: index)
            let isEdited = staged.isEdited(cell)
            return InspectedField(index: index, column: column, value: index < values.count ? values[index] : .null, isEditable: isWritable && known.contains(column.name) && canEdit(column.name, in: row),
                                  isEdited: isEdited, isServerDefault: !holdsDocuments && status == .inserted && !isEdited, isAbsent: document.map { $0[column.name] == nil } ?? false)
        }
        return InspectedRow(number: content.firstRowNumber + row, status: status, fields: fields)
    }

    /// `nil` for a row of a table.
    private func document(in row: Int) -> MongoDocument? { staged.document(row).flatMap { try? MongoDocument(extendedJSON: $0) } }

    /// Saves in the pending changes what is typed in the inspector. False when some field is not valid; then it shows why.
    func commitDrafts() -> Bool {
        guard selection.rows.count == 1, let row = selection.rows.first else {
            drafts.reset()
            return true
        }
        return drafts.commitAll { try commit(.text($1), to: GridCell(row: row, column: $0)) }
    }
}
