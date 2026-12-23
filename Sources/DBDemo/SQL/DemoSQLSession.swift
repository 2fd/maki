import DBCore

actor DemoSQLSession: DemoSession {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    nonisolated let link: DemoLink
    private let server: DemoServer<DemoDatabase>
    private var database: String

    init(engine: Engine, purpose: SessionPurpose, link: DemoLink, server: DemoServer<DemoDatabase>) {
        self.engine = engine
        self.purpose = purpose
        self.link = link
        self.server = server
        database = server.home
    }

    var serverInfo: ServerInfo { .demo(engine) }
    var currentDatabase: String? { database }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await link.send(.execute, timeout: options.timeout)
        return try server.read(database) { try DemoExecution(database: $0, isReadOnly: purpose.isReadOnly).run(text) }
            .map { $0.finished(rowLimit: options.rowLimit) }
    }

    func listDatabases() async throws -> [String] {
        try await link.send(.listDatabases)
        return server.names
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
        return try server.read(database) { try $0.browse(request) }.finished()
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
}
