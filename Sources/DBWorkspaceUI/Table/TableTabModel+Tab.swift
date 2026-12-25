import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation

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
        guard page == nil, !isLoading, failure == nil else { return }
        // The structure is free, and it is the rest of what there is to see.
        if waitsForConsent { loadOnlyStructure() } else { load(request) }
    }

    /// The user wants the rows, whatever they are the result of.
    func loadRows() { if page == nil, !isLoading { load(request) } }

    private func loadOnlyStructure() {
        guard structure.value == nil, !structure.isLoading else { return }
        loading = Task { await loadStructure(isFresh: false) }
    }

    func saveChanges(then completion: @escaping @MainActor () -> Void) {
        guard finishEditing() else { return }
        guard !staged.isEmpty else { return completion() }
        prepareReview(then: completion)
    }

    func close() {
        loading?.cancel()
        countingByHand?.cancel()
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
        case .addRow: return showsRows && isEditable && canInsert
        case .edit: return showsRows && holdsDocuments && isEditable && editableDocument != nil
        case .duplicateRows: return showsRows && isEditable && canInsert && !selection.rows.isEmpty
        case .deleteRows: return showsRows && isEditable && selection.rows.contains { staged.status(of: $0) != .deleted && canDelete($0) }
        case .restoreRows: return showsRows && isEditable && selection.rows.contains { staged.status(of: $0) == .deleted }
        case .filterByValue: return showsRows && focusedCell != nil
        case .showData: return face != .data
        case .showDocuments: return holdsDocuments && face != .documents
        case .showStructure: return face != .structure
        case .toggleFilters: return face != .structure
        case .refresh: return true
        case .countRows: return offersCount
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
        case .countRows: countRows()
        case .firstPage: change { $0.offset = 0 }
        case .previousPage: change { $0.offset = max(0, $0.offset - $0.limit) }
        case .nextPage: change { [pageStep] in $0.offset += pageStep }
        case .lastPage: if let lastPageOffset { change { $0.offset = lastPageOffset } }
        default: break
        }
    }
}
