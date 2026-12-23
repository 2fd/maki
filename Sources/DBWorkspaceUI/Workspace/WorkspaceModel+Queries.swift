import DBCore
import DBStore
import Foundation

/// Query tabs: where their text comes from, and where it goes when they close.
extension WorkspaceModel {
    /// Shows a query in a tab.
    public func newQuery(text: String = "") { insertQuery(QueryDraft(text: text, cursor: text.utf16.count)) }

    private func insertQuery(_ draft: QueryDraft, historyID: UUID? = nil, isPreview: Bool = false) {
        // The preview that gives its place also gives its number.
        let taken = Set(tabs.filter { !isPreview || !$0.isPreview }.compactMap(\.query?.number))
        let number = (1...).first { !taken.contains($0) } ?? 1
        insert(isPreview: isPreview) { .query(QueryTabModel(number: number, draft: draft, historyID: historyID, context: context)) }
        draftsChanged()
    }

    // MARK: Saved queries

    func open(_ query: SavedQuery, isPreview: Bool = false) {
        if let tab = tabs.first(where: { $0.query?.savedID == query.id }) {
            if !isPreview { tab.pin() }
            return selectTab(tab.id)
        }
        insertQuery(QueryDraft(text: query.text, savedID: query.id), isPreview: isPreview)
    }

    func rename(_ query: SavedQuery) {
        context.naming = QueryNaming(.rename, name: query.name) { [context] name in
            try await context.queries.rename(query.id, to: name)
        } onClose: { [context] in context.naming = nil }
    }

    /// The tab that shows it keeps the text.
    func delete(_ query: SavedQuery) {
        Task {
            do {
                try await context.queries.delete(query.id)
                for tab in tabs where tab.query?.savedID == query.id { tab.query?.savedID = nil }
                draftsChanged()
            } catch { failure = Failure("The query could not be deleted", because: error) }
        }
    }

    // MARK: History

    /// Does nothing with what an agent asked about the schema: there is no statement in it.
    func open(_ entry: HistoryEntry, isPreview: Bool = false) {
        guard entry.kind == .statement else { return }
        if let tab = tabs.first(where: { $0.query?.historyID == entry.id }) {
            if !isPreview { tab.pin() }
            return selectTab(tab.id)
        }
        insertQuery(QueryDraft(text: entry.statement, isCut: !entry.isStatementComplete), historyID: entry.id, isPreview: isPreview)
    }

    /// Adds the statement at the cursor of the query in front.
    func insert(_ entry: HistoryEntry) {
        guard let query = selectedTab?.query else { return open(entry) }
        query.insert(entry.statement, isCut: !entry.isStatementComplete)
    }

    // MARK: Closed queries and drafts

    private static let maximumClosedQueries = 20

    func remember(_ closed: [WorkspaceTab]) {
        closedQueries += closed.filter { !$0.isPreview }.compactMap(\.query).filter { !$0.isBlank }.map(\.draft)
        closedQueries = closedQueries.suffix(Self.maximumClosedQueries)
    }

    func reopenQuery() { if let draft = closedQueries.popLast() { insertQuery(draft) } }

    func restoreDrafts() {
        keepsDrafts = true
        var drafts: [QueryDraft] = []
        do { drafts = try context.services.drafts.drafts(for: id) } catch {
            failure = Failure("The queries that were open could not be read", detail: "Another version of the app may have written them. Their file is kept, and it is moved aside when there is something new to store.")
        }
        var front: WorkspaceTab.ID?
        for draft in drafts {
            insertQuery(draft)
            if draft.isSelected { front = selectedTabID }
        }
        if let front { selectTab(front) }
    }

    /// The queries of the user, in the order of their tabs. A preview has nothing of the user in it.
    private var drafts: [QueryDraft] {
        tabs.compactMap { tab in
            guard !tab.isPreview, let query = tab.query, !query.isBlank else { return nil }
            var draft = query.draft
            draft.isSelected = tab.id == selectedTabID
            return draft
        }
    }

    /// A failure is not shown: the text is still in the window, and the next change tries again.
    func storeDrafts() async {
        let store = context.services.drafts
        await Self.store(drafts, for: id, revision: store.nextRevision(), in: store)
    }

    /// For the end: nothing is stored after this.
    func storeDraftsNow() {
        storing?.cancel()
        guard keepsDrafts else { return }
        keepsDrafts = false
        let store = context.services.drafts
        try? store.save(drafts, for: id, revision: store.nextRevision())
    }

    @concurrent
    private static func store(_ drafts: [QueryDraft], for id: ConnectionConfig.ID, revision: Int, in store: DraftStore) async {
        try? store.save(drafts, for: id, revision: revision)
    }
}
