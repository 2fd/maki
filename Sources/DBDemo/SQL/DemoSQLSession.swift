import DBCore

actor DemoSQLSession: DemoSession {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    nonisolated let link: DemoLink
    private let place: DemoPlace
    private let access: UserAccess?
    private let server: DemoServer<DemoDatabase>
    private var database: String

    init(_ config: ConnectionConfig, purpose: SessionPurpose, link: DemoLink, server: DemoServer<DemoDatabase>) {
        engine = config.engine
        self.purpose = purpose
        self.link = link
        self.server = server
        place = DemoPlace(config, purpose)
        access = DemoPlace.access(of: config)
        database = server.home
    }

    var serverInfo: ServerInfo { place.serverInfo }
    var readOnlyGuarantee: ReadOnlyGuarantee { purpose.isReadOnly ? place.guarantee : .unchecked }
    func userAccess() -> UserAccess? { access }
    var currentDatabase: String? { place.hasDatabases ? database : nil }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await link.send(.execute, timeout: options.timeout)
        return try server.read(database) { try DemoExecution(database: $0, place: place, isReadOnly: purpose.isReadOnly).run(text) }
            .map { place.result($0).finished(rowLimit: options.rowLimit) }
    }

    func listDatabases() async throws -> [String] {
        try await link.send(.listDatabases)
        return place.hasDatabases ? server.names : []
    }

    func useDatabase(_ name: String) async throws {
        try await link.send(.useDatabase)
        guard server.contains(name) else { throw try server.read(database) { $0.dialect.missingDatabase(name) } }
        database = name
    }

    func listSchemas() async throws -> [String] {
        try await link.send(.listSchemas)
        return try server.read(database) { $0.schemas }
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await link.send(.listObjects)
        return try server.read(database) { $0.objects(schema: schema) }
    }

    func describe(_ object: ObjectRef) async throws -> ObjectStructure {
        try await link.send(.describe)
        return try server.read(database) { try $0.structure(of: object) }
    }

    func browse(_ request: BrowseRequest) async throws -> ResultSet {
        try await link.send(.browse)
        return place.result(try server.read(database) { try $0.browse(request) }).finished()
    }

    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        try await link.send(.count)
        return try server.read(database) { try $0.count(object, filter: filter) }
    }

    func preview(_ changes: ChangeSet) async throws -> [String] {
        try server.read(database) { try SQLBuilder(dialect: $0.dialect).statements(for: changes) }
    }

    func apply(_ changes: ChangeSet) async throws {
        try await link.send(.apply)
        try server.transaction(database) { database in
            guard !purpose.isReadOnly else { throw database.dialect.readOnly("update") }
            try database.apply(changes)
        }
    }

    /// For what a service knows about a statement before it runs.
    func read<Result: Sendable>(_ body: @Sendable (DemoDatabase) throws -> Result) throws -> Result { try server.read(database, body) }
}
