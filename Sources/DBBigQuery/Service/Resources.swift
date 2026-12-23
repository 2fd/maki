import DBCore

/// What the app needs of a table or a view. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/tables
struct TableResource: Sendable {
    let path: ObjectPath
    let type: String
    let location: String?
    let fields: [Field]
    /// Of a view. `nil` also when this account cannot read it.
    let query: String?
    let isLegacyView: Bool
    /// Without the rows that arrived a moment ago, which are in `rowsArriving`.
    let rows: Int64?
    let rowsArriving: Int64?
    let layout: [IndexInfo]
    let foreignKeys: [ForeignKeyInfo]

    init(_ reply: Reply, _ path: ObjectPath) throws {
        self.path = path
        type = reply.text("type")?.uppercased() ?? "TABLE"
        location = reply.text("location")
        fields = try Field.list(reply.object("schema"))
        let view = reply.object("view") ?? reply.object("materializedView")
        query = view?.text("query")
        // Without the key, BigQuery means legacy SQL. A materialized view has no such key, because it is never legacy.
        isLegacyView = reply.object("view").map { !$0.has("useLegacySql") || $0.flag("useLegacySql") } ?? false
        rows = reply.amount("numRows")
        rowsArriving = reply.object("streamingBuffer").map { $0.amount("estimatedRows") ?? 0 }
        layout = Self.layout(reply)
        foreignKeys = Self.foreignKeys(reply.object("tableConstraints"))
    }

    var isView: Bool { type == "VIEW" || type == "MATERIALIZED_VIEW" }
    /// Its data is not in BigQuery.
    var isExternal: Bool { type == "EXTERNAL" }
    /// The free listing of rows works. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/tabledata/list
    var hasFreeRows: Bool { !isView && !isExternal }
    var kind: ObjectKind { Self.kind(type) }

    static func kind(_ type: String?) -> ObjectKind {
        switch type?.uppercased() {
        case "VIEW": .view
        case "MATERIALIZED_VIEW": .materializedView
        case "EXTERNAL": .foreignTable
        default: .table
        }
    }

    /// What decides how much a query reads. None of it is unique, so nobody takes it for a key: see `Field.columnInfo`.
    private static func layout(_ reply: Reply) -> [IndexInfo] {
        var result: [IndexInfo] = []
        if let time = reply.object("timePartitioning") {
            result.append(IndexInfo(name: "partitions", columns: [time.text("field") ?? "_PARTITIONTIME"], method: "partition by \((time.text("type") ?? "time").lowercased())"))
        } else if let range = reply.object("rangePartitioning"), let field = range.text("field") {
            result.append(IndexInfo(name: "partitions", columns: [field], method: "partition by range"))
        }
        let clustering = reply.object("clustering")?.list("fields").compactMap { $0 as? String } ?? []
        if !clustering.isEmpty { result.append(IndexInfo(name: "clustering", columns: clustering, method: "cluster")) }
        let key = reply.object("tableConstraints")?.object("primaryKey")?.list("columns").compactMap { $0 as? String } ?? []
        if !key.isEmpty { result.append(IndexInfo(name: "primary key", columns: key, method: "primary key, not enforced")) }
        return result
    }

    private static func foreignKeys(_ constraints: Reply?) -> [ForeignKeyInfo] {
        (constraints?.objects("foreignKeys") ?? []).enumerated().compactMap { index, key in
            guard let target = key.object("referencedTable").flatMap({ ObjectPath($0, name: "tableId") }) else { return nil }
            let pairs = key.objects("columnReferences").compactMap { pair in pair.text("referencingColumn").flatMap { from in pair.text("referencedColumn").map { (from, $0) } } }
            return ForeignKeyInfo(name: key.text("name") ?? "foreign key \(index + 1)", columns: pairs.map(\.0), target: ObjectRef(schema: target.dataset, name: target.name),
                                  targetColumns: pairs.map(\.1))
        }
    }
}

/// A function or a procedure of a user. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/routines
struct RoutineResource: Sendable {
    let path: ObjectPath
    let type: String
    let language: String
    let body: String?
    /// It sends its arguments to a service of somebody.
    let isRemote: Bool
    let isSpark: Bool

    init(_ reply: Reply, _ path: ObjectPath) {
        self.path = path
        type = reply.text("routineType")?.uppercased() ?? ""
        language = reply.text("language")?.uppercased() ?? "SQL"
        body = reply.text("definitionBody")
        isRemote = reply.has("remoteFunctionOptions")
        isSpark = reply.has("sparkOptions")
    }
}
