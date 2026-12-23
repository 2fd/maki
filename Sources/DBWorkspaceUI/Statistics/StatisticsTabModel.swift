import DBCore
import Foundation
import Observation

/// What a Memcached server says about itself (KV-3).
@MainActor @Observable
final class StatisticsTabModel {
    enum Topic: String, CaseIterable, Hashable {
        case general, items, slabs, settings

        var title: String { rawValue.capitalized }
        fileprivate var command: String { self == .general ? "stats" : "stats \(rawValue)" }
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: Int
        let name: String, value: String
    }

    let context: WorkspaceContext
    var topic = Topic.general { didSet { if topic != oldValue { load() } } }
    var filter = ""
    private(set) var entries = Loadable<[Entry]>()
    /// Taken from the general ones, which stay while another topic is on screen.
    private(set) var summary: ServerSummary?
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(context: WorkspaceContext) { self.context = context }

    var shownEntries: [Entry] {
        let text = filter.trimmingCharacters(in: .whitespaces)
        return (entries.value ?? []).filter { text.isEmpty || $0.name.localizedStandardContains(text) }
    }

    func load() {
        loading?.cancel()
        entries = Loadable(value: entries.value, isLoading: true)
        loading = Task { [topic] in
            do {
                let sets = try await context.link.read { try await $0.execute(topic.command, options: ExecuteOptions(rowLimit: 10_000)) }
                guard !Task.isCancelled else { return }
                let rows = (sets.first?.rows ?? []).filter { $0.count > 1 }
                let loaded = rows.enumerated().map { Entry(id: $0, name: $1[0].displayText ?? "", value: $1[1].displayText ?? "") }
                entries = Loadable(value: loaded)
                if topic == .general { summary = ServerSummary(loaded) }
            } catch {
                guard !Task.isCancelled else { return }
                // The old numbers belong to another topic, or are not true any more.
                entries = Loadable(failure: Failure(error))
            }
        }
    }

    private func stop() {
        loading?.cancel()
        entries.isLoading = false
        if entries.value == nil { entries.failure = Failure("Loading was stopped.") }
    }
}

extension StatisticsTabModel: TabModel {
    var title: String { "Statistics" }
    var detail: String { "Server statistics" }
    var symbol: String { WorkspaceCommand.showStatistics.symbol }
    var unsavedChangeCount: Int { 0 }
    var isShowingSheet: Bool { false }
    var interruption: TabInterruption? { nil }
    var belongsToDatabase: Bool { true }

    func activate() { if entries.value == nil, !entries.isLoading, entries.failure == nil { load() } }
    func saveChanges(then completion: @escaping @MainActor () -> Void) { completion() }
    func discardChanges() {}
    func connectionChanged() {}
    func close() { loading?.cancel() }
    func finishEditing() -> Bool { true }

    func canPerform(_ command: WorkspaceCommand) -> Bool {
        switch command {
        case .refresh: true
        case .stop: entries.isLoading
        default: false
        }
    }

    func perform(_ command: WorkspaceCommand) {
        switch command {
        case .refresh: load()
        case .stop: stop()
        default: break
        }
    }
}

/// The few numbers that answer whether the cache works.
struct ServerSummary: Equatable, Sendable {
    struct Figure: Equatable, Identifiable, Sendable {
        let name: String, value: String
        /// What the number is compared with.
        var note: String?
        var id: String { name }
    }

    let figures: [Figure]

    /// The server writes the numbers as text, and may leave some out.
    init(_ entries: [StatisticsTabModel.Entry]) {
        let values = Dictionary(entries.map { ($0.name, $0.value) }) { first, _ in first }
        func number(_ name: String) -> Double? { values[name].flatMap { Double($0) }.flatMap { $0.isFinite && $0 >= 0 ? min($0, 1e18) : nil } }
        func count(_ number: Double) -> String { Int(number).formatted() }
        var figures: [Figure] = []
        if let items = number("curr_items") { figures.append(Figure(name: "Items", value: count(items), note: number("total_items").map { "\(count($0)) in total" })) }
        if let used = number("bytes") {
            let limit = number("limit_maxbytes").flatMap { $0 > 0 ? $0 : nil }
            figures.append(Figure(name: "Memory", value: Int(used).sizeText, note: limit.map { "\((used / $0).formatted(.percent.precision(.fractionLength(0...1)))) of \(Int($0).sizeText)" }))
        }
        if let hits = number("get_hits"), let misses = number("get_misses") {
            let reads = hits + misses
            figures.append(Figure(name: "Hit rate", value: reads > 0 ? (hits / reads).formatted(.percent.precision(.fractionLength(0...1))) : "–", note: "\(count(reads)) reads"))
        }
        if let evictions = number("evictions") { figures.append(Figure(name: "Evictions", value: count(evictions), note: evictions > 0 ? "memory ran out" : "memory was enough")) }
        if let connections = number("curr_connections") { figures.append(Figure(name: "Connections", value: count(connections), note: number("max_connections").map { "of \(count($0)) allowed" })) }
        if let uptime = number("uptime") { figures.append(Figure(name: "Uptime", value: Duration.seconds(min(uptime, 1e12)).remainingText)) }
        self.figures = figures
    }
}
