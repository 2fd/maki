import DBCore
import DBDesign
import DBLanguage
import DBStore
import Foundation
import Observation

/// The log of what agents asked for (SEC-3), newest first.
@MainActor @Observable
public final class AgentActivityModel {
    enum State: Equatable { case loading, loaded, failed(String) }

    private static let pageSize = 200
    private static let searchPause = Duration.milliseconds(200)

    private(set) var items: [ActivityItem] = []
    private(set) var state = State.loading
    var searchText = "" {
        didSet { if searchText != oldValue { searchChanged() } }
    }
    var selection: ActivityItem.ID? {
        didSet { if selection != oldValue { selectionChanged() } }
    }
    private(set) var selected: ActivityItem?
    /// The statement of `selected`, or `nil` if it is another kind of request.
    private(set) var statement: StatementText?

    @ObservationIgnored private let history: HistoryStore
    @ObservationIgnored private let sink: StoreAuditSink?
    /// Without it, nothing can be stopped from here.
    @ObservationIgnored let running: (any RunningRequests)?
    private var next: HistoryPage.Cursor?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var searching: Task<Void, Never>?

    /// - Parameters:
    ///   - sink: tells when there is something new.
    ///   - running: stops what has not ended.
    public init(history: HistoryStore, sink: StoreAuditSink? = nil, running: (any RunningRequests)? = nil) {
        self.history = history
        self.sink = sink
        self.running = running
    }

    var hasMore: Bool { next != nil }
    var isSearching: Bool { !searchText.allSatisfy(\.isWhitespace) }

    /// Loads, and keeps the list up to date until the task is cancelled.
    func follow() async {
        // Before loading, so that nothing is missed in between.
        let updates = await sink?.updates()
        await load()
        guard let updates else { return }
        for await _ in updates { await load() }
    }

    /// The first page again. What was already on screen stays until it arrives.
    func load() async {
        generation += 1
        let current = generation
        do {
            // As many as there were, so that a new entry does not shorten a list that the user made longer.
            let page = try await history.page(matching: filter, limit: max(Self.pageSize, min(items.count, 1_000)))
            guard current == generation else { return }
            items = page.entries.map(ActivityItem.init)
            next = page.next
            state = .loaded
            // The selected one may be gone, or may have ended.
            if let selection {
                if let item = items.first(where: { $0.id == selection }) { selected = item } else { self.selection = nil }
            }
        } catch {
            guard current == generation else { return }
            state = .failed(error.localizedDescription)
        }
    }

    func loadMore() async {
        guard let next, state == .loaded else { return }
        let current = generation
        do {
            let page = try await history.page(matching: filter, after: next, limit: Self.pageSize)
            guard current == generation, self.next == next else { return }
            items += page.entries.map(ActivityItem.init)
            self.next = page.next
        } catch {
            if current == generation { state = .failed(error.localizedDescription) }
        }
    }

    private var filter: HistoryFilter { HistoryFilter(text: searchText, origin: .agent) }

    private func searchChanged() {
        searching?.cancel()
        searching = Task {
            guard (try? await Task.sleep(for: Self.searchPause)) != nil else { return }
            await load()
        }
    }

    private func selectionChanged() {
        selected = items.first { $0.id == selection }
        statement = selected.flatMap { item in
            !item.isStatement ? nil : StatementText(item.entry.statement, language: QueryLanguage(engine: item.entry.engine ?? .postgres))
        }
    }
}
