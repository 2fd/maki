import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import Observation

/// One table, view or collection in a tab: the page of rows on screen, how it was asked for, and the changes that wait to be saved.
///
/// Every new request cancels the one before it, and nothing is written after a cancellation. So an old answer never replaces a
/// newer one, however fast the user changes pages or filters.
@MainActor @Observable
final class TableTabModel {
    enum Face: Hashable {
        case data
        /// The same rows as whole documents, for MongoDB (DOC-1).
        case documents
        case structure
    }

    /// Rows that match the filter in the whole table (DAT-2).
    enum Total: Equatable {
        case unknown, counting
        case known(RowCount)
    }

    /// The rows on screen and how they were asked for.
    struct Page {
        let request: BrowseRequest
        let result: ResultSet
        var total = Total.unknown
        var range: Range<Int> { request.offset..<(request.offset + result.rows.count) }
    }

    struct LoadFailure {
        let reason: Failure
        let request: BrowseRequest
        /// The rows on screen were loaded with another filter, so the new one is to blame.
        let isAboutFilter: Bool
    }

    let object: ObjectRef
    let database: String?
    let context: WorkspaceContext
    var face = Face.data

    private(set) var structure = Loadable<ObjectStructure>()
    private(set) var page: Page?
    /// What is on its way. The page on screen stays until it arrives.
    private(set) var pendingRequest: BrowseRequest?
    private(set) var failure: LoadFailure?

    /// Changes go through `stage`, which keeps undo and the grid up to date.
    private(set) var staged = StagedRows()
    private(set) var content = GridContent(loadID: 0, columns: [], rows: [])
    private(set) var selection = GridSelection()
    var layout = GridLayout()
    let drafts = FieldDrafts()

    var filter = FilterDraft()
    var isFilterBarVisible = false

    /// The sheet with the JSON of a document (DOC-3).
    private(set) var documentEditor: DocumentEditor?
    /// The sheet with the statements to save.
    private(set) var review: SaveReview?
    var export: ExportModel?
    /// Something that failed and has no place of its own, for an alert.
    var alert: Failure?

    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var preparing: Task<Void, Never>?
    /// Counts the changes, to notice one made while the statements were prepared.
    @ObservationIgnored private var revision = 0

    init(object: ObjectRef, context: WorkspaceContext) {
        self.object = object
        self.context = context
        database = context.link.database
        structure.value = context.catalog.knownStructure(of: object)
        // People who use MongoDB write filters, and a condition cannot reach inside a document.
        if context.connection.engine == .mongodb { filter.mode = .text }
    }

    // MARK: Loading

    /// The request on its way, or the one on screen.
    var request: BrowseRequest {
        pendingRequest ?? page?.request ?? BrowseRequest(object: object, limit: context.services.settings.rowsPerPage)
    }
    var isLoading: Bool { pendingRequest != nil }

    var total: Total {
        // The count of the old filter says nothing about the new one.
        if let pendingRequest, pendingRequest.filter != page?.request.filter { return .unknown }
        return page?.total ?? .unknown
    }

    /// - Parameters:
    ///   - keepsPlace: the same rows again, so the grid does not go back to the top.
    ///   - isFresh: something may have changed in the server: reads the structure and counts again.
    private func load(_ request: BrowseRequest, keepsPlace: Bool = false, isFresh: Bool = false) {
        loading?.cancel()
        pendingRequest = request
        failure = nil
        if page?.total == .counting { page?.total = .unknown }
        loading = Task {
            await loadStructure(isFresh: isFresh)
            guard !Task.isCancelled else { return }
            do {
                let result = try await context.link.read(in: .database(database)) { [ordered = ordered(request)] in try await $0.browse(ordered) }
                await context.cellEditorClosed(in: self)
                guard !Task.isCancelled else { return }
                pendingRequest = nil
                guard show(Page(request: request, result: result, total: isFresh || page?.request.filter != request.filter ? .unknown : total), keepsPlace: keepsPlace) else {
                    let reason = Failure("You changed \(rowNoun.plural) that the new answer does not have, so the old \(rowNoun.plural) stay.", detail: "Save or discard those changes first.")
                    failure = LoadFailure(reason: reason, request: request, isAboutFilter: false)
                    return
                }
                await count(result, of: request)
            } catch {
                guard !Task.isCancelled else { return }
                pendingRequest = nil
                failure = LoadFailure(reason: Failure(error, in: request.filter), request: request, isAboutFilter: page.map { $0.request.filter != request.filter } ?? false)
            }
        }
    }

    /// Rows that are equal in the sorted columns have no order among them, and then pages repeat some and skip others. The key decides,
    /// but it is not part of the order that the user chose.
    private func ordered(_ request: BrowseRequest) -> BrowseRequest {
        guard !request.sort.isEmpty, context.connection.engine.isSQL else { return request }
        let sorted = Set(request.sort.map(\.column))
        var request = request
        request.sort += (structure.value?.identityColumns ?? []).filter { !sorted.contains($0) }.map { SortOrder(column: $0) }
        return request
    }

    /// The rows are worth showing even if this fails; then they cannot be edited.
    private func loadStructure(isFresh: Bool) async {
        guard structure.value == nil || isFresh else { return }
        structure.isLoading = true
        do {
            let value = try await context.catalog.structure(of: object, isFresh: isFresh)
            guard !Task.isCancelled else { return }
            structure = Loadable(value: value)
        } catch {
            guard !Task.isCancelled else { return }
            structure = Loadable(value: structure.value, failure: Failure(error))
        }
    }

    /// Returns false if the user changed rows in the meantime that are not in the new page, or is typing in one: then the old one stays.
    private func show(_ page: Page, keepsPlace: Bool) -> Bool {
        let known = Dictionary((structure.value?.columns ?? []).map { ($0.name, $0) }) { first, _ in first }
        let columns = page.result.columns.map { known[$0.name] ?? ColumnInfo(name: $0.name, typeName: $0.typeName, kind: $0.kind) }
        let names = Set(columns.map(\.name))
        let key = structure.value?.identityColumns ?? []
        let loaded = StagedRows(loaded: page.result.rows, columns: columns, identity: key.allSatisfy(names.contains) ? key : [], documents: page.result.documents)
        guard let rebased = staged.rebased(onto: loaded) else { return false }
        let selectedRow = (keepsPlace || !drafts.isEmpty) && selection.rows.count == 1 ? selection.rows.first.flatMap { staged.row(like: $0, in: rebased) } : nil
        // The text in the inspector belongs to that row and to its columns.
        guard drafts.isEmpty || (selectedRow != nil && staged.columns.map(\.name) == columns.map(\.name)) else { return false }
        self.page = page
        staged = rebased
        forgetHistory()
        if columns.map(\.name) != content.columns.map(\.name) { layout = GridLayout() }
        selection = selectedRow.map { GridSelection(rows: [$0], cell: GridCell(row: $0, column: selection.cell?.column ?? 0)) } ?? GridSelection()
        refreshContent(loadID: keepsPlace ? content.loadID : content.loadID + 1)
        return true
    }

    /// The last page says how many rows there are. Otherwise the server counts them, after the rows are on screen.
    private func count(_ result: ResultSet, of request: BrowseRequest) async {
        // A page that was cut says nothing about the rows after it.
        if result.rows.count < request.limit, !result.isTruncated, !result.rows.isEmpty || request.offset == 0 {
            page?.total = .known(RowCount(value: request.offset + result.rows.count, isEstimate: false))
            return
        }
        guard total == .unknown else { return }
        page?.total = .counting
        let count = try? await context.count(request.object, filter: request.filter, in: database)
        guard !Task.isCancelled else { return }
        // No table has more, and the page numbers are calculated with it.
        page?.total = count.map { .known(RowCount(value: min(max($0.value, 0), 1 << 52), isEstimate: $0.isEstimate)) } ?? .unknown
    }

    private func stop() {
        loading?.cancel()
        if page?.total == .counting { page?.total = .unknown }
        structure.isLoading = false
        if let pendingRequest, page == nil { failure = LoadFailure(reason: Failure("Loading was stopped."), request: pendingRequest, isAboutFilter: false) }
        pendingRequest = nil
    }

    // MARK: Asking for other rows

    /// Asks before losing changes that are not saved.
    private func change(_ change: (inout BrowseRequest) -> Void) {
        var next = request
        change(&next)
        guard finishEditing() else { return }
        context.discardWork(of: [self], because: .reload) { [self] in load(next) }
    }

    func sort(by order: [SortOrder]) {
        context.host?.keep(self)
        change { ($0.sort, $0.offset) = (order, 0) }
    }

    func applyFilter() {
        context.host?.keep(self)
        change { ($0.filter, $0.offset, $0.limit) = (filter.rowFilter, 0, context.services.settings.rowsPerPage) }
    }

    func clearFilter() {
        filter = FilterDraft(mode: filter.mode)
        if request.filter != .none || failure != nil { applyFilter() }
    }

    func retry() {
        guard let request = failure?.request else { return }
        load(request, isFresh: structure.value == nil)
    }

    func dismissFailure() { failure = nil }

    // MARK: Pages

    var hasPreviousPage: Bool { page != nil && request.offset > 0 }
    var hasNextPage: Bool {
        guard let page, pageStep > 0 else { return false }
        // With the exact number, also while another page is on its way.
        if case .known(let count) = total, !count.isEstimate { return request.offset + pageStep < count.value }
        return !isLoading && (page.result.isTruncated || page.result.rows.count >= page.request.limit)
    }

    /// How far the next page is. The server can cut a page that is too large, and the next one starts where it was cut.
    private var pageStep: Int {
        if let page, page.result.isTruncated, pendingRequest == nil { page.result.rows.count } else { request.limit }
    }

    /// From 0. Only when the exact number of rows is known.
    private var lastPageOffset: Int? {
        guard let page, page.request.limit > 0, case .known(let count) = total, !count.isEstimate, count.value > 0 else { return nil }
        return (count.value - 1) / page.request.limit * page.request.limit
    }

    // MARK: Selection

    func select(_ new: GridSelection) {
        guard new != selection else { return }
        if new.rows != selection.rows, !drafts.isEmpty, !commitDrafts() {
            // The field with the mistake belongs to the old row, so go back to it. The grid already shows the new one, and it only
            // looks at the selection when it changes.
            let old = selection
            selection = new
            Task { selection = old }
            return
        }
        selection = new
    }

    /// Row and column that the commands act on.
    var focusedCell: GridCell? { selection.cell }

    // MARK: Staged changes

    var editBlocker: EditBlocker? {
        if context.connection.safeMode == .readOnly { return .safeMode }
        guard object.kind.isEditable else { return .kind(object.kind) }
        guard structure.value != nil else { return structure.failure.map { .structureUnavailable($0.message) } }
        return staged.identity.isEmpty && page != nil ? .noIdentity : nil
    }
    var isEditable: Bool { page != nil && structure.value != nil && editBlocker == nil }
    /// Documents are edited whole: a cell cannot say the type of its value.
    var canEditCells: Bool { isEditable && !holdsDocuments }
    /// The rows are documents, which can also be shown as JSON.
    var holdsDocuments: Bool { context.connection.engine == .mongodb }

    /// Makes a change that can be undone.
    func stage(_ action: String, _ change: (inout StagedRows) -> Void) {
        let old = staged
        change(&staged)
        registerUndo(action, restoring: old)
        context.host?.keep(self)
        stagedChanged()
    }

    private func registerUndo(_ action: String, restoring old: StagedRows) {
        guard let undoManager = context.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { tab in
            let current = tab.staged
            tab.staged = old
            tab.registerUndo(action, restoring: current)
            tab.stagedChanged()
            tab.context.host?.reveal(tab)
        }
        undoManager.setActionName(action)
    }

    private func stagedChanged() {
        revision += 1
        let rows = selection.rows.filteredIndexSet { $0 < staged.rowCount }
        if rows != selection.rows { selection = GridSelection(rows: rows, cell: selection.cell.flatMap { rows.contains($0.row) ? $0 : nil }) }
        refreshContent(loadID: content.loadID)
    }

    /// The rows on screen are not the ones that undo knows.
    private func forgetHistory() {
        revision += 1
        context.undoManager?.removeAllActions(withTarget: self)
    }

    private func refreshContent(loadID: Int) {
        let isEditable = canEditCells
        let known = Set((structure.value?.columns ?? []).map(\.name))
        content = GridContent(
            loadID: loadID, columns: staged.columns.map { GridColumn($0, isEditable: isEditable && known.contains($0.name)) }, rows: staged.shownRows,
            rowStatus: staged.rowStatus, editedCells: staged.editedCells, firstRowNumber: (page?.request.offset ?? 0) + 1)
    }

    func connectionChanged() { refreshContent(loadID: content.loadID) }

    // MARK: Documents

    /// The only selected row, if it has a document that can change.
    private var editableDocument: Int? {
        guard selection.rows.count == 1, let row = selection.rows.first, staged.status(of: row) != .deleted, staged.isIdentified(row), staged.document(row) != nil else { return nil }
        return row
    }

    /// - Parameter row: `nil` for a new document.
    func editDocument(_ row: Int?) {
        guard isEditable, holdsDocuments else { return }
        let document = row.flatMap(staged.document), old = staged
        guard document?.utf8.count ?? 0 <= DocumentEditor.maximumLength else { return alert = Failure("This document is too long to edit here. Use an update in a query to change it.") }
        documentEditor = DocumentEditor(document: document, isNew: row.map { staged.status(of: $0) == .inserted } ?? true) { [self] new in
            guard let new else {
                documentEditor = nil
                return nil
            }
            // The rows can arrive again while the sheet is open, so the number may be the one of another document by now.
            var number = row.flatMap { staged.document($0) == document ? $0 : old.row(like: $0, in: staged) }
            guard row == nil || number.map({ staged.document($0) == document && staged.status(of: $0) != .deleted }) == true else {
                return "The rows were loaded again, and this document is not there any more as it was. Copy your text, cancel, and edit the document again."
            }
            documentEditor = nil
            stage(row == nil ? "Add document" : "Edit document") { staged in
                if let number { staged.replace(number, with: new) } else { number = staged.insert(new) }
            }
            if let number { select(GridSelection(rows: [number], cell: GridCell(row: number, column: selection.cell?.column ?? 0))) }
            return nil
        }
    }

    // MARK: Saving

    private func prepareReview(then completion: @escaping @MainActor () -> Void) {
        preparing?.cancel()
        let revision = revision, summary = staged.summary
        let changes = ChangeSet(object: object, columns: staged.columns, changes: staged.changes)
        preparing = Task {
            do {
                let statements = try await context.link.read(in: .database(database)) { try await $0.preview(changes) }
                let review = await SaveReview.prepare(changes: changes, summary: summary, statements: statements, database: database, context: context) { [self] in
                    self.review = nil
                    saved()
                    completion()
                }
                guard !Task.isCancelled else { return }
                preparing = nil
                // Otherwise that change would be missing in the statements, and lost after saving.
                guard revision == self.revision else { return prepareReview(then: completion) }
                self.review = review
            } catch {
                guard !Task.isCancelled else { return }
                preparing = nil
                alert = Failure(error)
            }
        }
    }

    /// Reads the rows again: the server may have filled in or changed values.
    private func saved() {
        staged = staged.saved
        forgetHistory()
        // Another request can take the place of this one before it finishes, and it would keep the old number.
        page?.total = .unknown
        load(request, keepsPlace: true, isFresh: true)
    }

    /// Closes the sheet and keeps the changes.
    func cancelReview() {
        guard review?.isSaving != true else { return }
        review = nil
    }

    /// After a save that nobody knows if it worked, or one that other changes made impossible.
    func discardAndReload() {
        guard review?.isSaving != true else { return }
        review = nil
        discardChanges()
        load(request, keepsPlace: true, isFresh: true)
    }
}

// MARK: - Tab

extension TableTabModel: TabModel {
    var title: String { object.name }
    var detail: String { "\(object.qualifiedName), \(object.kind.noun)" }
    var symbol: String { object.kind.symbol }
    /// Also the row that is being written in the inspector.
    var unsavedChangeCount: Int { staged.summary.total + (!drafts.isEmpty && selection.rows.first.flatMap(staged.status) == nil ? 1 : 0) }
    var belongsToDatabase: Bool { true }
    var isShowingSheet: Bool { review != nil || export != nil || documentEditor != nil }
    var interruption: TabInterruption? { nil }

    func activate() {
        if page == nil, !isLoading, failure == nil { load(request) }
    }

    func saveChanges(then completion: @escaping @MainActor () -> Void) {
        guard finishEditing() else { return }
        guard !staged.isEmpty else { return completion() }
        prepareReview(then: completion)
    }

    func discardChanges() {
        staged = staged.original
        drafts.reset()
        forgetHistory()
        stagedChanged()
    }

    func close() {
        loading?.cancel()
        preparing?.cancel()
        export?.cancel()
        forgetHistory()
    }

    func finishEditing() -> Bool { commitDrafts() }

    func title(of command: WorkspaceCommand) -> String? {
        guard holdsDocuments else { return nil }
        return switch command {
        case .addRow: "Add document…"
        case .edit: "Edit document…"
        case .duplicateRows: "Duplicate documents"
        case .deleteRows: "Delete documents"
        case .restoreRows: "Restore documents"
        case .showData: "Show as grid"
        default: nil
        }
    }

    func canPerform(_ command: WorkspaceCommand) -> Bool {
        let showsRows = face != .structure && page != nil
        switch command {
        // Saving takes what is being typed first.
        case .saveChanges: return !staged.isEmpty || !drafts.isEmpty || context.hasTextInCellEditor
        case .discardChanges: return !staged.isEmpty || !drafts.isEmpty
        case .export: return page != nil
        case .copy(let format): return showsRows && !selection.rows.isEmpty && format.exportFormat(engine: context.connection.engine, object: object) != nil
        case .addRow: return showsRows && isEditable
        case .edit: return showsRows && holdsDocuments && isEditable && editableDocument != nil
        case .duplicateRows: return showsRows && isEditable && !selection.rows.isEmpty
        case .deleteRows: return showsRows && isEditable && selection.rows.contains { staged.status(of: $0) != .deleted }
        case .restoreRows: return showsRows && isEditable && selection.rows.contains { staged.status(of: $0) == .deleted }
        case .filterByValue: return showsRows && focusedCell != nil
        case .showData: return face != .data
        case .showDocuments: return holdsDocuments && face != .documents
        case .showStructure: return face != .structure
        case .toggleFilters: return face != .structure
        case .refresh: return true
        case .stop: return isLoading || total == .counting
        case .firstPage, .previousPage: return showsRows && hasPreviousPage
        case .nextPage: return showsRows && hasNextPage
        case .lastPage: return showsRows && hasNextPage && lastPageOffset != nil
        default: return false
        }
    }

    func perform(_ command: WorkspaceCommand) {
        switch command {
        case .saveChanges: saveChanges {}
        // Undo brings them back, so it does not ask.
        case .discardChanges:
            drafts.reset()
            stage("Discard changes") { $0 = $0.original }
        case .export: export = makeExport()
        case .copy(let format): copyRows(as: format)
        case .addRow: if holdsDocuments { editDocument(nil) } else { addRow() }
        case .edit: if let row = editableDocument { editDocument(row) }
        case .duplicateRows: duplicateRows()
        case .deleteRows: deleteRows(selection.rows)
        case .restoreRows: restoreRows()
        case .filterByValue: filterByFocusedValue()
        case .showData: face = .data
        case .showDocuments: face = .documents
        case .showStructure: face = .structure
        case .toggleFilters: toggleFilterBar()
        case .refresh:
            context.discardWork(of: [self], because: .reload) { [self] in load(request, keepsPlace: page != nil, isFresh: true) }
        case .stop: stop()
        case .firstPage: change { $0.offset = 0 }
        case .previousPage: change { $0.offset = max(0, $0.offset - $0.limit) }
        case .nextPage: change { [pageStep] in $0.offset += pageStep }
        case .lastPage: if let lastPageOffset { change { $0.offset = lastPageOffset } }
        default: break
        }
    }
}
