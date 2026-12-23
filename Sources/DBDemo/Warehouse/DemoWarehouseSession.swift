import DBCore

/// BigQuery: every statement is tried before it runs, and what costs money says so first (BQ-2, BQ-5).
actor DemoWarehouseSession: DemoSession, QueryEstimating {
    private struct Offer: Hashable { let object: String, filter: RowFilter, sort: [DBCore.SortOrder], isCount: Bool }

    nonisolated let engine = Engine.bigquery
    nonisolated let purpose: SessionPurpose
    nonisolated let link: DemoLink
    private let base: DemoSQLSession
    private let place: BigQueryProject
    private let limit: Int64
    /// What the user was told that costs money, and asked for again.
    private var offers: Set<Offer> = []

    init(_ base: DemoSQLSession, _ config: ConnectionConfig) {
        self.base = base
        purpose = base.purpose
        link = base.link
        limit = config.maximumBytesPerQuery
        place = if case .bigQuery(let place) = config.endpoint { place } else { BigQueryProject(project: "example-project") }
    }

    private var isAgent: Bool { if case .agent = purpose { true } else { false } }

    var serverInfo: ServerInfo { get async { await base.serverInfo } }
    var readOnlyGuarantee: ReadOnlyGuarantee { get async { await base.readOnlyGuarantee } }
    var currentDatabase: String? { nil }

    // MARK: Before running

    func estimate(_ text: String) async throws -> QueryEstimate {
        try await link.send(.estimate)
        let trial = try await check(text)
        if let estimate = await link.estimate { return estimate }
        return trial.estimate(for: place, limit: limit)
    }

    private func check(_ text: String) async throws -> DemoTrial {
        let trial = try await base.read { try DemoTrial(text, in: $0) }, type = trial.type.replacing("_", with: " ")
        guard purpose.isReadOnly || isAgent else { return trial }
        if trial.isScript { throw DBError.unsupported("Send one statement at a time: a script cannot be checked before it runs.") }
        if purpose.isReadOnly, trial.kind != .read { throw SQLDialect.bigquery.readOnly(type) }
        if trial.kind != .read, !trial.isChangeOfRows {
            throw DBError.unsupported("In BigQuery, agents can run queries and changes of rows. BigQuery calls this \(type), so it was not run.")
        }
        return trial
    }

    // MARK: Statements

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let trial = try await check(text)
        if let bytes = trial.bytes, bytes > limit {
            throw DBError.server(ServerError(message: "Query exceeded limit for bytes billed: \(limit). \(bytes) or higher required.", code: "bytesBilledLimitExceeded",
                                             hint: "This connection lets a query read \(ByteText.size(limit)) at most. "
                                                 + "Read fewer columns or partitions, or change the limit in the settings of the connection."))
        }
        var results = try await base.execute(text, options: options)
        if let bytes = trial.bytes, !results.isEmpty {
            (results[results.count - 1].bytesRead, results[results.count - 1].bytesBilled) = (bytes, bytes)
            results[results.count - 1].notices.append("BigQuery read \(ByteText.size(bytes)) and charges for \(ByteText.size(bytes)).")
        }
        return results
    }

    func listDatabases() async throws -> [String] { try await base.listDatabases() }
    func useDatabase(_ name: String) async throws { try await base.useDatabase(name) }
    func listSchemas() async throws -> [String] { try await base.listSchemas() }
    func listObjects(schema: String?) async throws -> [ObjectInfo] { try await base.listObjects(schema: schema) }
    func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await base.describe(object) }

    // MARK: Rows

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        try await offer(Offer(object: request.object.qualifiedName, filter: request.filter, sort: request.sort, isCount: false), of: request.object)
        return try await base.browse(request)
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await offer(Offer(object: object.qualifiedName, filter: filter, sort: [], isCount: true), of: object)
        return try await base.count(object, filter: filter)
    }

    /// The first time it throws what the rows cost, unless they are free. Asking for the same again is how the user says yes.
    private func offer(_ offer: Offer, of object: ObjectRef) async throws {
        let isStored = try await base.read { try $0.tables[$0.index(of: object)].view == nil }
        guard !isStored || offer.filter != .none || !offer.sort.isEmpty else { return }
        let subject = offer.isCount ? "Counting these rows" : !isStored ? "A view" : offer.filter != .none ? "A filter" : "An order"
        guard !isAgent else { throw DBError.unsupported("\(subject) needs a query, which costs money. Send the query itself.") }
        guard offers.insert(offer).inserted else { return }
        let estimate = try await base.read { try DemoTrial("SELECT * FROM \(object.qualifiedName)", in: $0) }.estimate(for: place, limit: limit)
        throw DBError.unsupported((["\(subject) needs a query, and BigQuery charges for it. \(estimate.summary)"] + estimate.warnings.map(\.message)
            + [DBError.nothingRanYet]).joined(separator: " "))
    }

    // MARK: Editing (BQ-6)

    private static let readOnlyTables = DBError.unsupported("The tables of BigQuery cannot be edited here yet. Write a statement such as UPDATE in a query.")
    func preview(_ changes: ChangeSet) async throws -> [String] { throw Self.readOnlyTables }
    func apply(_ changes: ChangeSet) async throws { throw Self.readOnlyTables }
}
