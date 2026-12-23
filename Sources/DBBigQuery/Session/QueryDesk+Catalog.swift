import DBCore
import Foundation

// What there is in the project, by the listings of the service, which are free. A query of INFORMATION_SCHEMA costs 10 MB each time.

extension QueryDesk {
    private static let largestList = 100_000

    func datasets() async throws -> [String] {
        try await list(["projects", place.project, "datasets"], "datasets", "The project has") { $0.object("datasetReference")?.text("datasetId") }
    }

    func objects(in dataset: String) async throws -> [ObjectInfo] {
        try await list(["projects", place.project, "datasets", dataset, "tables"], "tables", "The dataset “\(dataset)” has") { table in
            table.object("tableReference")?.text("tableId").map { ObjectInfo(ref: ObjectRef(schema: dataset, name: $0, kind: TableResource.kind(table.text("type")))) }
        }
    }

    /// Of every dataset.
    func objects() async throws -> [ObjectInfo] {
        let datasets = try await datasets()
        return try await withThrowingTaskGroup(of: (Int, [ObjectInfo]).self) { group in
            var lists: [Int: [ObjectInfo]] = [:], next = 0, count = 0
            func start() {
                guard next < datasets.count else { return }
                group.addTask { [next] in (next, try await objectsIfAllowed(in: datasets[next])) }
                next += 1
            }
            for _ in 0..<8 { start() }
            while let (index, objects) = try await group.next() {
                lists[index] = objects
                count += objects.count
                guard count <= Self.largestList else { throw Self.tooMany("The project has") }
                start()
            }
            return lists.sorted { $0.key < $1.key }.flatMap(\.value)
        }
    }

    /// One that is not for this account, or that was deleted a moment ago, does not hide the others.
    private func objectsIfAllowed(in dataset: String) async throws -> [ObjectInfo] {
        do { return try await objects(in: dataset) } catch DBError.server(let error) where error.code == "accessDenied" || error.code == ServiceFailure.Reason.notFound { return [] }
    }

    private static func tooMany(_ owner: String) -> DBError { .unsupported("\(owner) more than \(largestList.formatted(.number.locale(Locale(identifier: "en_US")))) names, which are too many to list.") }

    private func list<Item: Sendable>(_ path: [String], _ key: String, _ owner: String, read: @escaping @Sendable (Reply) -> Item?) async throws -> [Item] {
        var items: [Item] = [], token: String?, pages = 0
        repeat {
            let page = try await service.get(path, ["maxResults": "1000", "pageToken": token]) { reply in (items: reply.objects(key).compactMap(read), next: reply.text("nextPageToken")) }
            items += page.items
            token = page.next.flatMap { $0.isEmpty ? nil : $0 }
            pages += 1
            guard items.count <= Self.largestList, pages <= Self.largestList / 100 else { throw Self.tooMany(owner) }
        } while token != nil
        return items
    }

    // MARK: One object

    /// - Throws: when the name has no dataset, and neither does the connection.
    func path(of object: ObjectRef) throws(DBError) -> ObjectPath {
        guard let dataset = object.schema ?? place.dataset else { throw .unsupported("Write the dataset before the name, as in “dataset.\(object.name)”.") }
        return ObjectPath(project: place.project, dataset: dataset, name: object.name)
    }

    func structure(of object: ObjectRef) async throws -> ObjectStructure {
        let table = try await service.table(path(of: object))
        // The definition of a table costs a query, and nobody asked for it.
        let ddl = table.isView ? table.query.map { "CREATE \(table.kind == .view ? "VIEW" : "MATERIALIZED VIEW") \(SQLDialect.bigquery.quotedIdentifier(table.path.description)) AS\n\($0)" } : nil
        return ObjectStructure(ref: ObjectRef(schema: table.path.dataset, name: table.path.name, kind: table.kind), columns: table.fields.map(\.columnInfo),
                               indexes: table.layout, foreignKeys: table.foreignKeys, ddl: ddl)
    }
}
