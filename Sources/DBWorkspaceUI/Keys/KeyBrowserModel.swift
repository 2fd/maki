import DBCore
import Foundation
import Observation

/// The keys of the sidebar (KV-1, KV-3). They are read in pages and never all at once: a server can have millions.
@MainActor @Observable
final class KeyBrowserModel {
    static let pageSize = 1_000
    /// More than this is of no use to look at, and the search finds the others.
    static let maximumKeys = 100_000
    private static let largestPage = 5_000
    /// A page can come back empty. After this many without reaching the goal, the user decides whether to go on.
    private static let maximumPages = 1_000

    /// What is written in the field. Nothing is asked until the user presses Return, except to go back to all the keys.
    var text = "" {
        didSet { if text.isEmpty, !search.isEmpty { runSearch() } }
    }
    /// What the keys on screen were searched with.
    private(set) var search = ""
    /// `nil` until the first answer.
    private(set) var tree: KeyTree? { didSet { rows = tree?.rows(expanded: expandedGroups) ?? [] } }
    /// The lines of the list. Kept, because with 100,000 of them it cannot be made again in every update.
    private(set) var rows: [KeyTree.Row] = []
    private(set) var count = 0
    /// Keys in the whole database, if the server says it.
    private(set) var total: Int?
    private(set) var isComplete = false
    private(set) var isLoading = false
    private(set) var failure: Failure?
    /// The server refuses to list its keys. Only an exact key can be found.
    private(set) var isListingRefused = false
    var expandedGroups: Set<String> = [] { didSet { if expandedGroups != oldValue { rows = tree?.rows(expanded: expandedGroups) ?? [] } } }
    /// A group has no tab, so the list remembers it here until another tab comes to the front.
    var selectedGroup: String?

    /// There is a key that is called exactly like the search.
    @ObservationIgnored var onExactMatch: (@MainActor (LoadedKey) -> Void)?
    @ObservationIgnored private let link: SessionLink
    @ObservationIgnored private var keys = KeyCollection()
    @ObservationIgnored private var cursor: String?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Counts the changes to the keys, to notice one that arrives while the tree is built.
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var resets = 0

    init(link: SessionLink) { self.link = link }

    // MARK: What to ask

    private var hasWildcards: Bool { search.contains { "*?[\\".contains($0) } }

    /// A text without wildcards finds the names that contain it, which is what people expect of a search field.
    var pattern: String? { search.isEmpty ? nil : hasWildcards ? search : "*\(search)*" }

    var isSearchPending: Bool { text.trimmingCharacters(in: .whitespaces) != search }

    func runSearch() {
        search = text.trimmingCharacters(in: .whitespaces)
        expandedGroups = []
        start(goal: Self.pageSize, opensMatch: true)
    }

    /// Looks for everything under a group, also what is not loaded yet.
    func search(in group: String) {
        text = group.map { "*?[]\\".contains($0) ? "\\\($0)" : String($0) }.joined() + ":*"
        runSearch()
    }

    /// The same search again, up to as many keys as there were. The user already saw what it found, and may be somewhere else now.
    func reload() { start(goal: max(count, Self.pageSize), opensMatch: false) }

    var canLoadMore: Bool { !isLoading && !isComplete && tree != nil && count < Self.maximumKeys }
    func loadMore() { resume(goal: count + Self.pageSize) }
    func loadAll() { resume(goal: Self.maximumKeys) }

    func stop() {
        loading?.cancel()
        isLoading = false
    }

    /// For another database: forgets everything.
    func reset() {
        stop()
        resets += 1
        (keys, cursor, tree, count, total, isComplete, failure, isListingRefused) = (KeyCollection(), nil, nil, 0, nil, false, nil, false)
        (search, expandedGroups, selectedGroup) = ("", [], nil)
        text = ""
    }

    // MARK: Loading

    private func start(goal: Int, opensMatch: Bool) {
        run { [self] in
            let match = try await exactMatch()
            guard !Task.isCancelled else { return }
            if opensMatch, let match { onExactMatch?(match) }
            do {
                try await readPages(goal: goal, startingWith: match)
            } catch DBError.unsupported {
                guard !Task.isCancelled else { return }
                keys = KeyCollection([match].compactMap(\.self))
                (cursor, isComplete, isListingRefused, total) = (nil, true, true, nil)
                await updateTree()
            }
        }
    }

    private func resume(goal: Int) {
        guard canLoadMore else { return }
        run { [self] in try await readPages(goal: goal, startingWith: nil, isNew: false) }
    }

    /// Cancels the work before it. Nothing is written after a cancellation, so an old answer never replaces a newer one.
    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        loading?.cancel()
        (isLoading, failure) = (true, nil)
        loading = Task {
            do { try await work() } catch {
                guard !Task.isCancelled else { return }
                failure = Failure(error)
            }
            if !Task.isCancelled { isLoading = false }
        }
    }

    private func readPages(goal: Int, startingWith match: LoadedKey?, isNew: Bool = true) async throws {
        var isFirst = isNew
        var cursor = isNew ? nil : cursor
        for _ in 0..<Self.maximumPages {
            let limit = min(max(goal - (isFirst ? 0 : keys.list.count), Self.pageSize), Self.largestPage)
            let page = try await link.readKeys { [pattern, cursor] in try await $0.scanKeys(pattern: pattern, cursor: cursor, limit: limit) }
            guard !Task.isCancelled else { return }
            if isFirst { (keys, isListingRefused, total) = (KeyCollection([match].compactMap(\.self)), false, nil) }
            keys.add(page.keys.map { LoadedKey($0) })
            cursor = page.nextCursor
            (self.cursor, isComplete) = (cursor, cursor == nil)
            await updateTree()
            guard !Task.isCancelled else { return }
            if isFirst {
                // With few results, looking inside each group is a nuisance.
                if !search.isEmpty, count <= 100 { expandedGroups = Set(tree?.groups ?? []) }
                if search.isEmpty, !isComplete { total = await countKeys() }
                guard !Task.isCancelled else { return }
            }
            isFirst = false
            if cursor == nil || keys.list.count >= goal { return }
        }
    }

    /// Asks for the key by its name, which is fast in any server and the only way in some.
    private func exactMatch() async throws -> LoadedKey? {
        guard !search.isEmpty, !hasWildcards else { return nil }
        let key = Data(search.utf8)
        do {
            return try await link.readKeys { try await $0.readKey(key, limit: 1) }.map(LoadedKey.init)
        } catch DBError.unsupported, DBError.server {
            // It cannot be the name of a key there, or this user may not read it. The list can still have others.
            return nil
        }
    }

    /// Only to show the progress, so a failure is not important.
    private func countKeys() async -> Int? {
        let sets = try? await link.read { session in try await session.execute(session.engine == .redis ? "DBSIZE" : "stats", options: ExecuteOptions()) }
        guard let rows = sets?.first?.rows else { return nil }
        let value = rows.count == 1 && rows[0].count == 1 ? rows[0][0] : rows.first { $0.count == 2 && $0[0] == .text("curr_items") }?[1]
        return value?.displayText.flatMap { Int($0) }.flatMap { $0 >= 0 ? $0 : nil }
    }

    // MARK: Changes

    func key(_ id: Data) -> LoadedKey? { keys.key(id) }

    /// A key was read again. Nothing happens if it is not in the list.
    func update(_ key: LoadedKey) {
        guard keys.replace(key.id, with: key) else { return }
        Task { await updateTree() }
    }

    func renamed(_ old: Data, to name: Data) {
        guard let key = keys.key(old), keys.replace(old, with: key.renamed(to: name)) else { return }
        Task { await updateTree() }
    }

    func remove(_ removed: [Data]) {
        guard keys.remove(removed) else { return }
        total = total.map { max($0 - removed.count, 0) }
        Task { await updateTree() }
    }

    /// Reads a key again that no tab shows.
    func refresh(_ key: Data) {
        Task {
            guard let detail = try? await link.readKeys({ try await $0.readKey(key, limit: 1) }) else { return }
            update(LoadedKey(detail))
        }
    }

    /// Returns once the tree has every key, also the ones that change while it is built: a load ends after this, and it must not end with
    /// an old tree on screen.
    private func updateTree() async {
        revision += 1
        let start = resets
        var current = 0, list: [LoadedKey] = [], tree: KeyTree
        repeat {
            (current, list) = (revision, keys.list)
            tree = await KeyTree.build(from: list)
            guard start == resets else { return }
        } while current != revision
        (self.tree, count) = (tree, list.count)
    }
}

/// Keys without repetitions: a scan can return the same one twice.
private struct KeyCollection {
    private(set) var list: [LoadedKey] = []
    private var positions: [Data: Int] = [:]

    init(_ keys: [LoadedKey] = []) { add(keys) }

    mutating func add(_ keys: [LoadedKey]) {
        for key in keys {
            if let position = positions[key.id] { list[position] = key } else {
                positions[key.id] = list.count
                list.append(key)
            }
        }
    }

    func key(_ id: Data) -> LoadedKey? { positions[id].map { list[$0] } }

    /// Returns false if there is no such key.
    mutating func replace(_ old: Data, with new: LoadedKey) -> Bool {
        guard let position = positions[old] else { return false }
        if old != new.id, positions[new.id] != nil { return remove([old]) }
        positions[old] = nil
        positions[new.id] = position
        list[position] = new
        return true
    }

    mutating func remove(_ keys: [Data]) -> Bool {
        let removed = Set(keys.filter { positions[$0] != nil })
        guard !removed.isEmpty else { return false }
        self = KeyCollection(list.filter { !removed.contains($0.id) })
        return true
    }
}
