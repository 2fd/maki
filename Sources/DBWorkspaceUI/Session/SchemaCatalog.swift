import DBCore
import DBStore
import Foundation
import Observation

/// Something that comes from the server. The last value stays while a newer one is on its way.
struct Loadable<Value: Sendable>: Sendable {
    var value: Value?
    var failure: Failure?
    var isLoading = false
}

/// What the server has: databases, schemas, objects and their structure. Everything reads it from here, so the sidebar, the
/// tabs and the editor agree and nothing is asked twice.
@MainActor @Observable
final class SchemaCatalog {
    private(set) var databases: [String] = []
    /// Of PostgreSQL, and the datasets of BigQuery.
    private(set) var schemas: [String] = []
    private(set) var schema: String?
    /// Tables, views and collections of `schema`.
    private(set) var objects = Loadable<[ObjectInfo]>()
    /// What the other schemas have, for Open Quickly. Empty until somebody asks for it, because the sidebar must not wait for it.
    private var everything = Loadable<[ObjectInfo]>()
    /// The one that the connection names, to start in it.
    @ObservationIgnored var usualSchema: @MainActor () -> String? = { nil }
    /// What the last window of this connection knew, to show it until the server answers (WIN-9). It is asked once.
    @ObservationIgnored var stored: (@MainActor () async -> SchemaSnapshot?)?
    @ObservationIgnored var store: @MainActor (SchemaSnapshot) async -> Void = { _ in }
    /// The objects are the stored ones: the server has not confirmed them.
    @ObservationIgnored private var isFromLastTime = false
    /// Somebody asked before the list of schemas arrived.
    @ObservationIgnored private var isElsewhereWanted = false
    @ObservationIgnored private var structures: [ObjectRef: ObjectStructure] = [:]
    /// Only for suggestions.
    @ObservationIgnored private var suggestions = Suggestions()
    @ObservationIgnored private let link: SessionLink
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loadingElsewhere: Task<Void, Never>?

    init(link: SessionLink) { self.link = link }

    /// Reads the lists again. Cancels the previous read, so an old answer never replaces a newer one.
    func reload() {
        loading?.cancel()
        objects.isLoading = true
        objects.failure = nil
        (structures, suggestions) = ([:], Suggestions())
        forgetElsewhere()
        loading = Task { await load() }
    }

    func selectSchema(_ name: String) {
        guard name != schema else { return }
        schema = name
        objects = Loadable()
        reload()
    }

    /// For another database: forgets everything but the list of databases.
    func reset() {
        loading?.cancel()
        (schemas, schema, structures, suggestions) = ([], nil, [:], Suggestions())
        objects = Loadable()
        forgetElsewhere()
    }

    func stop() {
        loading?.cancel()
        objects.isLoading = false
        loadingElsewhere?.cancel()
        everything.isLoading = false
    }

    // MARK: Other schemas

    var isLoadingElsewhere: Bool { everything.isLoading }
    var objectsElsewhere: [ObjectInfo] { (everything.value ?? []).filter { $0.ref.schema != schema } }

    /// Reads them once until the next refresh. A failure is not shown: the current schema is still there, and the next time asks again.
    func loadObjectsElsewhere() {
        isElsewhereWanted = schemas.isEmpty
        guard schemas.count > 1, everything.value == nil, !everything.isLoading else { return }
        everything.isLoading = true
        loadingElsewhere = Task {
            let found = try? await link.read { try await $0.listObjects(schema: nil) }
            guard !Task.isCancelled else { return }
            everything = Loadable(value: found?.sorted { $0.ref.name.localizedStandardCompare($1.ref.name) == .orderedAscending })
        }
    }

    private func forgetElsewhere() {
        loadingElsewhere?.cancel()
        everything = Loadable()
    }

    /// - Parameter isFresh: asks the server even if the structure is known.
    func structure(of object: ObjectRef, isFresh: Bool = false) async throws -> ObjectStructure {
        if !isFresh, let known = structures[object] { return known }
        let database = link.database
        let structure = try await link.read { try await $0.describe(object) }
        if database == link.database { structures[object] = structure }
        return structure
    }

    // MARK: Suggestions

    private struct Suggestions {
        /// Tasks and not values: who types quickly asks for the same many times before the first answer.
        var columns: [ObjectRef: Task<[ColumnInfo], Never>] = [:]
        var objects: [String: Task<[ObjectInfo], Never>] = [:]
    }

    /// For the editor: empty if they cannot be read, and then it does not ask again until the next refresh. It never opens a session.
    func suggestedColumns(of object: ObjectRef) async -> [ColumnInfo] {
        if let known = structures[object] { return known.columns }
        if let asked = suggestions.columns[object] { return await asked.value }
        guard case .connected = link.status else { return [] }
        let task = Task { (try? await structure(of: object))?.columns ?? [] }
        suggestions.columns[object] = task
        return await task.value
    }

    /// The objects of any schema.
    func suggestedObjects(in name: String) async -> [ObjectInfo] {
        if name == schema { return objects.value ?? [] }
        if let asked = suggestions.objects[name] { return await asked.value }
        guard case .connected = link.status else { return [] }
        let task = Task { [link] in (try? await link.read { try await $0.listObjects(schema: name) }) ?? [] }
        suggestions.objects[name] = task
        return await task.value
    }

    func knownStructure(of object: ObjectRef) -> ObjectStructure? { structures[object] }

    /// The session has to start in the same database, because a table that is opened now belongs to it.
    private func showStored() async {
        guard let read = stored else { return }
        stored = nil
        guard let last = await read(), !Task.isCancelled, link.start(in: last.database) else { return }
        (databases, schemas, schema) = (last.databases, last.schemas, last.schema)
        (objects.value, isFromLastTime) = (last.objects, true)
    }

    private func load() async {
        await showStored()
        guard !Task.isCancelled else { return }
        do {
            let schemas = try await link.read { try await $0.listSchemas() }
            guard !Task.isCancelled else { return }
            self.schemas = schemas
            if isElsewhereWanted, !schemas.isEmpty { loadObjectsElsewhere() }
            if schema == nil || !schemas.contains(schema ?? "") { schema = preferredSchema(schemas) }
            let objects = try await link.read { [schema] in try await $0.listObjects(schema: schema) }
            guard !Task.isCancelled else { return }
            self.objects = Loadable(value: objects.sorted { $0.ref.name.localizedStandardCompare($1.ref.name) == .orderedAscending })
            isFromLastTime = false
        } catch {
            guard !Task.isCancelled else { return }
            objects.isLoading = false
            objects.failure = Failure(error)
            guard case .connected = link.status else { return }
            // The server answers and does not give the list, so nothing says that the old one is still true.
            if isFromLastTime { (objects.value, isFromLastTime) = (nil, false) }
        }
        // Last, because the list of tables is what the user waits for. Without permission to list them, the current one is enough. A service has none.
        let databases = try? await link.read { try await $0.listDatabases() }
        guard !Task.isCancelled else { return }
        self.databases = databases ?? self.databases
        guard objects.failure == nil, let found = objects.value, link.database == link.startingDatabase else { return }
        await store(SchemaSnapshot(database: link.database, databases: self.databases, schemas: schemas, schema: schema, objects: found))
    }

    private func preferredSchema(_ schemas: [String]) -> String? { [usualSchema(), "public"].compactMap(\.self).first(where: schemas.contains) ?? schemas.first }
}
