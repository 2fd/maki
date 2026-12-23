import DBCore
import DBDesign
import DBLanguage
import Foundation
import Observation

/// One key in a tab: its value, whatever its type, and what can be changed in it (KV-1…KV-3).
@MainActor @Observable
final class KeyTabModel {
    private(set) var key: LoadedKey
    let context: WorkspaceContext

    private(set) var loaded: KeyDetail?
    private(set) var isLoading = false
    private(set) var failure: Failure?
    /// It expired, or somebody deleted it.
    private(set) var isMissing = false
    private(set) var duration = Duration.zero

    private(set) var content = GridContent(loadID: 0, columns: [], rows: [])
    var selection = GridSelection()
    var layout = GridLayout()
    let drafts = FieldDrafts()

    /// A string as bytes instead of text.
    var showsBytes = false
    /// The text of a string while the user edits it.
    var draft: String? { didSet { if draft != nil, oldValue == nil { context.host?.keep(self) } } }
    var draftSelection = 0..<0
    /// The value that the draft started from.
    @ObservationIgnored private var draftBase: DBValue?

    var export: ExportModel?
    var alert: Failure?

    /// The one of the window when the key was first read: the same name in another database is another key.
    @ObservationIgnored private var place: SessionLink.Scope?
    @ObservationIgnored private var limit: Int
    @ObservationIgnored private var loading: Task<Void, Never>?

    /// A longer text would stop the window while it is laid out in an editor.
    nonisolated static let maximumEditable = 1_000_000

    init(_ key: LoadedKey, context: WorkspaceContext) {
        self.key = key
        self.context = context
        limit = context.services.settings.rowsPerPage
    }

    var type: KeyType { key.info.type }
    var engine: Engine { context.connection.engine }

    // MARK: Loading

    private func load(limit: Int? = nil) {
        loading?.cancel()
        (isLoading, failure) = (true, nil)
        let limit = limit ?? self.limit
        loading = Task {
            do {
                if place == nil {
                    try await context.link.connect()
                    place = .database(context.link.database)
                }
                let start = ContinuousClock.now
                let detail = try await context.link.readKeys(in: place ?? .any) { [id = key.id] in try await $0.readKey(id, limit: limit) }
                let duration = ContinuousClock.now - start
                await context.cellEditorClosed(in: self)
                guard !Task.isCancelled else { return }
                (isLoading, self.duration, self.limit) = (false, duration, limit)
                show(detail)
            } catch {
                guard !Task.isCancelled else { return }
                (isLoading, failure) = (false, Failure(error))
            }
        }
    }

    private func show(_ new: KeyDetail?) {
        guard let new else {
            (loaded, isMissing, draft) = (nil, true, nil)
            selection = GridSelection()
            return context.keys.remove([key.id])
        }
        // The rows can come in another order.
        let selected = selection.rows.count == 1 ? selection.rows.first.flatMap { content.rows.indices.contains($0) ? content.rows[$0].first : nil } : nil
        let row = selected.flatMap { value in new.content.rows.firstIndex { $0.first == value } }
        (loaded, isMissing) = (new, false)
        key = LoadedKey(new)
        isJSON = text.map(JSONText.isJSON) ?? false
        refreshContent()
        selection = row.map { GridSelection(rows: [$0], cell: GridCell(row: $0, column: selection.cell?.column ?? 0)) } ?? GridSelection()
        context.keys.update(key)
    }

    private func refreshContent() {
        guard hasElements, let set = loaded?.content else { return content = GridContent(loadID: 0, columns: [], rows: []) }
        content = GridContent(loadID: 0, columns: set.columns.map(GridColumn.init), rows: set.rows)
        guard canEditFields, content.columns.count > 1 else { return }
        (content.columns[1].isEditable, content.columns[1].isNullable) = (true, false)
    }

    private func stop() {
        loading?.cancel()
        isLoading = false
        if loaded == nil { failure = Failure("Loading was stopped.") }
    }

    func retry() { load() }

    // MARK: What it holds

    /// Fields, members or entries, and not a single value.
    var hasElements: Bool {
        switch type {
        case .hash, .list, .set, .sortedSet, .stream: true
        case .string, .other: false
        }
    }

    /// The value of a string, or of a type with only one.
    var value: DBValue? { hasElements ? nil : loaded?.content.rows.first?.first }
    var text: String? { if case .text(let text)? = value { text } else { nil } }
    var isCut: Bool { loaded?.content.isTruncated ?? false }

    /// Elements in the server, also the ones that were not read.
    var elementCount: Int { loaded.map { $0.totalCount ?? $0.content.rows.count } ?? 0 }

    /// The limit for reading more elements. `nil` when they are all here, or there are too many to show.
    var nextLimit: Int? {
        guard hasElements, isCut, limit < StatementResult.maximumRows else { return nil }
        return min(limit * 10, StatementResult.maximumRows)
    }
    func loadMore() { if let nextLimit { load(limit: nextLimit) } }

    // MARK: What can be changed

    var isReadOnly: Bool { context.connection.safeMode == .readOnly }
    var canChangeKey: Bool { !isReadOnly && loaded != nil }
    var canRename: Bool { canChangeKey && engine == .redis && draft == nil }
    var canEditFields: Bool { canChangeKey && type == .hash }

    /// Why the value of a string cannot be edited, even though this connection can write.
    var valueBlocker: String? {
        guard type == .string, let value, draft == nil else { return nil }
        if isCut { return "Only the start of this value was read, so it cannot be edited here." }
        guard let text else { return value.isNull ? nil : "This value is not text. Use the console to change it." }
        return text.utf8.count > Self.maximumEditable ? "This value is too long to edit here. Use the console to change it." : nil
    }
    var canEditValue: Bool { canChangeKey && type == .string && text != nil && valueBlocker == nil && draft == nil }

    /// JSON gets colours and line numbers. The rest is only text.
    private(set) var isJSON = false

    /// Byte by byte: two texts that look the same can be stored in different ways.
    private var isDraftChanged: Bool { draft.map { Data($0.utf8) != draftBase?.keyBytes } ?? false }

    /// The field with the focus.
    var selectedField: (name: DBValue, value: DBValue)? {
        guard type == .hash, selection.rows.count == 1, let index = selection.rows.first, content.rows.indices.contains(index), content.rows[index].count > 1 else { return nil }
        return (content.rows[index][0], content.rows[index][1])
    }

    var isDraftCompact: Bool { draft.map { !$0.utf8.contains(0x0A) } ?? false }

    /// Only moves the white space of a JSON value, so numbers and texts stay as they are.
    func reformat() {
        if let draft { self.draft = isDraftCompact ? JSONText.pretty(draft) : JSONText.compact(draft) }
    }

    func ask(_ kind: KeyChange.Kind, onSaved: @escaping @MainActor () -> Void = {}) {
        context.keyChange = KeyChange(kind, key: key, flags: loaded?.attributes["flags"] ?? "0", context: context, onSaved: onSaved)
    }

    /// The new text of a field, from the grid. The sheet shows it before it is saved.
    func propose(_ input: GridInput, at cell: GridCell) throws {
        guard canEditFields, content.rows.indices.contains(cell.row), content.rows[cell.row].count > 1, case .text(let text) = input else { return }
        let (name, value) = (content.rows[cell.row][0], content.rows[cell.row][1])
        guard case .text = value else { throw DBError.unsupported("This value is not text. Use the console to change it.") }
        ask(.field(name: name, old: value))
        context.keyChange?.fieldValue = text
    }

    private func editField() throws {
        guard let field = selectedField else { return }
        guard case .text = field.value else { throw DBError.unsupported("This value is not text. Use the console to change it.") }
        ask(.field(name: field.name, old: field.value))
    }

    /// The window made the change. The value is read again: the server may have more to say about it.
    func changed(_ mutation: KeyMutation) {
        if case .rename(_, let name) = mutation { key = key.renamed(to: name) }
        load()
    }

    // MARK: Inspector

    /// `nil` unless exactly one element is selected.
    var inspectedRow: InspectedRow? {
        guard selection.rows.count == 1, let index = selection.rows.first, let set = loaded?.content, content.rows.indices.contains(index) else { return nil }
        return InspectedRow(number: index + 1, values: content.rows[index], columns: set.columns)
    }

    /// The elements on screen that are selected.
    private var selectedSet: ResultSet {
        ResultSet(columns: loaded?.content.columns ?? [], rows: selection.rows.filter(content.rows.indices.contains).map { content.rows[$0] })
    }
}

// MARK: - Tab

extension KeyTabModel: TabModel {
    var title: String { key.name.isEmpty ? "Empty name" : key.name }
    var detail: String { "\(title), \(type.noun)" }
    var symbol: String { "key" }
    var unsavedChangeCount: Int { isDraftChanged ? 1 : 0 }
    var isShowingSheet: Bool { export != nil }
    var interruption: TabInterruption? { nil }
    var belongsToDatabase: Bool { true }

    func activate() { if loaded == nil, !isLoading, failure == nil, !isMissing { load() } }

    func saveChanges(then completion: @escaping @MainActor () -> Void) {
        guard isDraftChanged, let draft, let draftBase else { return completion() }
        ask(.value(new: draft, old: draftBase)) { [self] in
            self.draft = nil
            completion()
        }
    }

    func discardChanges() { draft = nil }
    func connectionChanged() { refreshContent() }

    func close() {
        loading?.cancel()
        export?.cancel()
    }

    func finishEditing() -> Bool { true }

    func title(of command: WorkspaceCommand) -> String? {
        switch command {
        case .addRow: "Add field…"
        case .deleteRows: "Delete field…"
        case .edit: type == .hash ? "Edit field…" : "Edit value"
        default: nil
        }
    }

    func canPerform(_ command: WorkspaceCommand) -> Bool {
        switch command {
        case .saveChanges: isDraftChanged
        case .discardChanges: draft != nil
        case .edit: canEditValue || (canEditFields && selectedField != nil)
        case .addRow: canEditFields
        case .deleteRows: canEditFields && selectedField != nil
        case .renameKey: canRename
        case .setExpiration, .deleteKey: canChangeKey
        case .refresh: true
        case .stop: isLoading
        case .export: hasElements && loaded != nil
        case .copy(let format): hasElements && !selection.rows.isEmpty && CopyFormat.options(for: engine).contains(format)
        default: false
        }
    }

    func perform(_ command: WorkspaceCommand) {
        switch command {
        case .saveChanges: saveChanges {}
        // Esc does this too, and undo does not bring the text back.
        case .discardChanges: context.discardWork(of: [self], because: .discard) { [self] in discardChanges() }
        case .edit:
            if canEditValue { (draftBase, draft, draftSelection) = (value, text, 0..<0) } else {
                do { try editField() } catch { alert = Failure(error) }
            }
        case .addRow: ask(.newField)
        case .deleteRows: if let field = selectedField { ask(.deleteField(name: field.name)) }
        case .renameKey: ask(.rename)
        case .setExpiration: ask(.expiration)
        case .deleteKey: ask(.delete)
        case .refresh:
            context.discardWork(of: [self], because: .reload) { [self] in
                draft = nil
                load()
            }
        case .stop: stop()
        case .export:
            export = ExportModel(result: loaded?.content ?? ResultSet(), name: title, table: ObjectRef(name: title), selection: selectedSet, context: context) { [weak self] in self?.export = nil }
        case .copy(let format):
            do { try context.copy(selectedSet, as: format, layout: layout, table: ObjectRef(name: title)) } catch { alert = Failure(error) }
        default: break
        }
    }
}
