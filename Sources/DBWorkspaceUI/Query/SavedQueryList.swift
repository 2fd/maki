import DBCore
import DBStore
import Foundation
import Observation

/// The saved queries of the connection (QRY-4). The sidebar, the tabs and Open Quickly read them from here.
@MainActor @Observable
final class SavedQueryList {
    private(set) var queries = Loadable<[SavedQuery]>()
    @ObservationIgnored private let store: SavedQueriesStore
    @ObservationIgnored private let connectionID: UUID
    @ObservationIgnored private let engine: Engine
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(store: SavedQueriesStore, connection: ConnectionConfig) {
        self.store = store
        (connectionID, engine) = (connection.id, connection.engine)
    }

    func query(_ id: SavedQuery.ID?) -> SavedQuery? { id.flatMap { id in queries.value?.first { $0.id == id } } }

    func load() {
        loading?.cancel()
        queries.isLoading = true
        loading = Task {
            do {
                let found = try await store.queries(for: connectionID, engine: engine)
                if !Task.isCancelled { queries = Loadable(value: found) }
            } catch {
                if !Task.isCancelled { queries = Loadable(value: queries.value, failure: Failure(error)) }
            }
        }
    }

    /// Adds a query. Throws a message for the user when the name is not valid.
    func add(name: String, text: String) async throws -> SavedQuery {
        let query = SavedQuery(connectionID: connectionID, engine: engine, name: try checked(name), text: text)
        return try await save(query)
    }

    func rename(_ id: SavedQuery.ID, to name: String) async throws {
        guard var query = query(id) else { return }
        query.name = try checked(name, except: id)
        _ = try await save(query)
    }

    func update(_ id: SavedQuery.ID, text: String) async throws {
        guard var query = query(id) else { return }
        query.text = text
        _ = try await save(query)
    }

    func delete(_ id: SavedQuery.ID) async throws {
        try await store.delete(id)
        queries.value?.removeAll { $0.id == id }
    }

    private func save(_ query: SavedQuery) async throws -> SavedQuery {
        let saved = try await store.save(query)
        var all = (queries.value ?? []).filter { $0.id != saved.id }
        all.insert(saved, at: all.firstIndex { saved.name.localizedStandardCompare($0.name) == .orderedAscending } ?? all.endIndex)
        queries.value = all
        return saved
    }

    private func checked(_ name: String, except id: SavedQuery.ID? = nil) throws -> String {
        let name = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { throw Failure("Enter a name.") }
        guard name.count <= 200 else { throw Failure("Enter a shorter name.") }
        if let other = queries.value?.first(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            throw Failure("There is already a query called “\(other.name)”.")
        }
        return name
    }
}

/// Asks for the name of a query, to save it or to rename it.
@MainActor @Observable
final class QueryNaming: Identifiable {
    enum Purpose { case save, rename }

    let purpose: Purpose
    /// A focused field writes the same text again, and that is no reason to hide the message.
    var name: String { didSet { if name != oldValue { failure = nil } } }
    private(set) var failure: Failure?
    @ObservationIgnored private let commit: @MainActor (String) async throws -> Void
    @ObservationIgnored private let onClose: @MainActor () -> Void
    @ObservationIgnored private var isCommitting = false

    init(_ purpose: Purpose, name: String, commit: @escaping @MainActor (String) async throws -> Void, onClose: @escaping @MainActor () -> Void) {
        self.purpose = purpose
        self.name = name
        self.commit = commit
        self.onClose = onClose
    }

    /// Closes the sheet if it worked. Otherwise it says why.
    func submit() {
        guard !isCommitting else { return }
        isCommitting = true
        Task {
            do {
                try await commit(name)
                onClose()
            } catch { failure = Failure(error) }
            isCommitting = false
        }
    }

    func cancel() { onClose() }
}
