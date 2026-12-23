import DBCore
import DBStore
import Foundation
import Observation

/// What was run on this connection, by the user and by agents, newest first (QRY-4).
@MainActor @Observable
final class HistoryList {
    /// Words that must all appear.
    var search = "" { didSet { if search != oldValue { load(after: .milliseconds(200)) } } }
    private(set) var entries = Loadable<[HistoryEntry]>()
    private(set) var hasMore = false

    @ObservationIgnored private let store: HistoryStore
    @ObservationIgnored private let connectionID: UUID
    @ObservationIgnored private var next: HistoryPage.Cursor?
    @ObservationIgnored private var loading: Task<Void, Never>?

    static let pageSize = 200

    init(store: HistoryStore, connectionID: UUID) {
        self.store = store
        self.connectionID = connectionID
    }

    /// Reads the first page again. The entries on screen stay until it arrives.
    func load(after delay: Duration = .zero) {
        loading?.cancel()
        entries.isLoading = true
        loading = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await read(after: nil)
        }
    }

    func loadMore() {
        guard let next, !entries.isLoading else { return }
        entries.isLoading = true
        loading = Task { await read(after: next) }
    }

    private func read(after cursor: HistoryPage.Cursor?) async {
        do {
            let page = try await store.page(matching: HistoryFilter(text: search, connectionID: connectionID), after: cursor, limit: Self.pageSize)
            guard !Task.isCancelled else { return }
            entries = Loadable(value: (cursor == nil ? [] : entries.value ?? []) + page.entries)
            (next, hasMore) = (page.next, page.next != nil)
        } catch {
            guard !Task.isCancelled else { return }
            entries = Loadable(value: entries.value, failure: Failure(error))
        }
    }

    /// Something was just run and stored, perhaps in the place of what said that it was running. Does nothing if nobody looked at the list yet.
    func added(_ entry: HistoryEntry) {
        guard let known = entries.value else { return }
        if let index = known.firstIndex(where: { $0.id == entry.id }), !entries.isLoading {
            entries.value?[index] = entry
            return
        }
        // A page on its way may have been read before this entry was written.
        if search.isEmpty, !entries.isLoading { entries.value?.insert(entry, at: 0) } else { load() }
    }

    func delete(_ id: HistoryEntry.ID) {
        entries.value?.removeAll { $0.id == id }
        Task {
            do { try await store.delete(id) } catch { entries.failure = Failure(error) }
        }
    }

    func clear() {
        loading?.cancel()
        Task {
            do {
                try await store.clear(connectionID: connectionID)
                (entries, next, hasMore) = (Loadable(value: []), nil, false)
            } catch { entries.failure = Failure(error) }
        }
    }
}
