import DBCore
import DBDesign
import DBStore
import Foundation

extension QueryTabModel: TabModel {
    var title: String { savedQuery?.name ?? "Query \(number)" }
    var detail: String { isBlank ? title : "\(title): \(text.shortened(to: 120))" }
    var symbol: String { savedQuery == nil ? "chevron.left.forwardslash.chevron.right" : "bookmark" }
    /// Rows of tables. The text is never lost: it stays in the drafts, and a closed query can be opened again.
    var unsavedChangeCount: Int { 0 }
    var belongsToDatabase: Bool { false }
    var isShowingSheet: Bool { confirmation != nil || export != nil }
    var interruption: TabInterruption? { isRunning ? .query : hasOpenTransaction ? .transaction : nil }

    func activate() {}
    func saveChanges(then completion: @escaping @MainActor () -> Void) { completion() }
    func discardChanges() {}
    func finishEditing() -> Bool { true }


    func close() {
        stop()
        export?.cancel()
        link.close()
    }

    // MARK: Commands

    func title(of command: WorkspaceCommand) -> String? {
        switch command {
        case .saveChanges: savedQuery == nil ? "Save query…" : "Save query"
        case .showData where language == .mongo: "Show as grid"
        default: nil
        }
    }

    func canPerform(_ command: WorkspaceCommand) -> Bool {
        switch command {
        case .run, .runAll: canRun
        case .stop: phase != .idle
        case .saveChanges: !isBlank && savedQuery?.text != text
        case .saveQueryAs: !isBlank
        case .previousResult, .nextResult: results.count > 1
        case .showData: showsDocuments && selectedResult?.set.documents != nil
        case .showDocuments: !showsDocuments && selectedResult?.set.documents != nil
        case .export: selectedResult?.hasRows == true
        case .copy(let format): selectedResult?.selection.rows.isEmpty == false && CopyFormat.options(for: context.connection.engine).contains(format)
        // The list of tables is read again.
        case .refresh: true
        default: false
        }
    }

    func perform(_ command: WorkspaceCommand) {
        switch command {
        case .run: run()
        case .runAll: runAll()
        case .stop: stop()
        case .saveChanges: save()
        case .saveQueryAs: saveAs()
        case .previousResult: moveResult(by: -1)
        case .nextResult: moveResult(by: 1)
        case .showData: showsDocuments = false
        case .showDocuments: showsDocuments = true
        case .export: export = makeExport()
        case .copy(let format): copyRows(as: format)
        default: break
        }
    }

    private func moveResult(by step: Int) {
        guard let index = results.firstIndex(where: { $0.id == selectedResultID }) else { return }
        selectedResultID = results[(index + step + results.count) % results.count].id
    }

    // MARK: Saved queries

    var savedQuery: SavedQuery? { context.queries.query(savedID) }

    private func save() {
        guard let savedQuery else { return saveAs() }
        Task {
            do { try await context.queries.update(savedQuery.id, text: text) } catch { alert = Failure(error) }
        }
    }

    private func saveAs() {
        let name = savedQuery.map { "\($0.name) copy" } ?? QueryStatement.split(text, language: language).first?.title(language: language) ?? ""
        context.naming = QueryNaming(.save, name: name) { [self] name in
            savedID = try await context.queries.add(name: name, text: text).id
            context.host?.keep(self)
            context.host?.draftsChanged()
        } onClose: { [context] in context.naming = nil }
    }

    // MARK: Rows

    /// For an `INSERT`, which needs the name of a table.
    private func insertTarget(for result: StatementResult) -> ObjectRef {
        SQLDialect(engine: context.connection.engine).flatMap(result.statement.onlyTable) ?? ObjectRef(name: "query_result")
    }

    private func copyRows(as format: CopyFormat) {
        guard let result = selectedResult else { return }
        do { try context.copy(result.selectedSet, as: format, layout: result.layout, table: insertTarget(for: result)) } catch { alert = Failure(error) }
    }

    private func makeExport() -> ExportModel? {
        guard let result = selectedResult, result.hasRows else { return nil }
        return ExportModel(result: result.set, name: title, table: insertTarget(for: result), selection: result.selectedSet, context: context) { [weak self] in self?.export = nil }
    }
}
