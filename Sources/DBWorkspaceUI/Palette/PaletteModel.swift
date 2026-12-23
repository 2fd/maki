import DBCore
import DBDesign
import DBStore
import Foundation
import Observation

/// Open Quickly, and the list of databases: type some letters, press Return (WIN-5).
@MainActor @Observable
final class PaletteModel {
    enum Mode { case everything, databases }

    enum Target: Hashable {
        case object(ObjectRef)
        case query(SavedQuery.ID)
        case schema(String)
        case database(String)
    }

    struct Item: Identifiable {
        let id: Target
        let title: String
        /// How a saved query starts, or the schema of an object that is not in the current one.
        var detail: String?
        let kind: String
        let symbol: String
        var isCurrent = false
        var match: FuzzyMatch?

        var qualifiedTitle: String { if case .object(let object) = id { object.qualifiedName } else { title } }
    }

    let mode: Mode
    var query = "" { didSet { if query != oldValue { selection = 0 } } }
    /// Where everything is a database, to say it in every row is noise.
    var showsKinds: Bool { mode == .everything }
    /// Position in `items`.
    private(set) var selection = 0
    @ObservationIgnored private weak var workspace: WorkspaceModel?

    private static let maximumItems = 100

    init(_ mode: Mode, workspace: WorkspaceModel) {
        self.mode = mode
        self.workspace = workspace
        if mode == .everything { workspace.catalog.loadObjectsElsewhere() }
    }

    var prompt: String {
        guard mode == .everything else { return "Switch to database" }
        return switch workspace?.connection.engine {
        case .postgres, .mysql: "Open a table, view, database or saved query"
        case .sqlite, .bigquery: "Open a table, view or saved query"
        case .mongodb: "Open a collection, database or saved query"
        case .redis, .memcached, nil: "Open a saved query or database"
        }
    }

    /// True while the server has not answered and there is nothing to choose from.
    var isLoading: Bool {
        guard let catalog = workspace?.catalog else { return false }
        return (catalog.objects.isLoading && candidates.isEmpty) || (mode == .everything && catalog.isLoadingElsewhere)
    }

    /// The best matches, best first. Without text, everything in its natural order.
    var items: [Item] {
        guard !query.allSatisfy(\.isWhitespace) else { return Array(candidates.prefix(Self.maximumItems)) }
        // With a dot, the user is writing the schema too.
        let isQualified = query.contains(".")
        return FuzzyMatcher.rank(candidates, query: query, limit: Self.maximumItems) { isQualified ? $0.qualifiedTitle : $0.title }.map { item, match in
            var item = item
            // The match has positions in the text that was compared.
            if !isQualified || item.qualifiedTitle == item.title { item.match = match }
            return item
        }
    }

    private static func item(for object: ObjectRef, detail: String? = nil) -> Item {
        Item(id: .object(object), title: object.name, detail: detail, kind: object.kind.noun.sentenceCased, symbol: object.kind.symbol)
    }

    private var candidates: [Item] {
        guard let workspace else { return [] }
        let catalog = workspace.catalog, current = workspace.link.database, engine = workspace.connection.engine
        let known = catalog.databases.contains(current ?? "") ? catalog.databases : [current].compactMap(\.self) + catalog.databases
        let databases = known.map { Item(id: .database($0), title: engine.databaseTitle($0), kind: "Database", symbol: "cylinder", isCurrent: $0 == current) }
        guard mode == .everything else { return databases }
        let objects = (catalog.objects.value ?? []).map { Self.item(for: $0.ref) }
        // Last, so that between two that match equally the one of the current schema goes first.
        let others = catalog.objectsElsewhere.map { Self.item(for: $0.ref, detail: $0.ref.schema) }
        let queries = (workspace.context.queries.queries.value ?? []).map { Item(id: .query($0.id), title: $0.name, detail: $0.text.shortened(to: 60), kind: "Saved query", symbol: "bookmark") }
        let schemas = catalog.schemas.map { Item(id: .schema($0), title: $0, kind: "Schema", symbol: "square.stack.3d.up", isCurrent: $0 == catalog.schema) }
        return objects + queries + schemas + databases + others
    }

    // MARK: Keys

    func move(by step: Int) {
        let count = items.count
        if count > 0 { selection = (selection + step + count) % count }
    }

    /// Opens the selected item, or another one after a click.
    func choose(_ item: Item? = nil) {
        let items = items
        guard let workspace, let target = item ?? (items.indices.contains(selection) ? items[selection] : nil) else { return }
        close()
        switch target.id {
        case .object(let object): workspace.open(object)
        case .query(let id): if let query = workspace.context.queries.query(id) { workspace.open(query) }
        case .schema(let name): workspace.catalog.selectSchema(name)
        case .database(let name): workspace.useDatabase(name)
        }
    }

    func close() { workspace?.palette = nil }
}
