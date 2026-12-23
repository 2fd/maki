import DBCore
import Foundation

actor DemoKeyValueSession: DemoSession, KeyValueSession {
    nonisolated let engine: Engine
    nonisolated let purpose: SessionPurpose
    nonisolated let link: DemoLink
    private let server: DemoServer<DemoKeyspace>
    private var database: String

    init(engine: Engine, purpose: SessionPurpose, link: DemoLink, server: DemoServer<DemoKeyspace>) {
        self.engine = engine
        self.purpose = purpose
        self.link = link
        self.server = server
        database = server.home
    }

    var serverInfo: ServerInfo { .demo(engine) }
    var currentDatabase: String? { engine == .redis ? database : nil }

    // MARK: Keys

    func scanKeys(pattern: String?, cursor: String?, limit: Int) async throws -> KeyPage {
        try await link.send(.scanKeys)
        return try server.read(database) { try $0.page(pattern: pattern, cursor: cursor, limit: limit) }
    }

    func readKey(_ key: Data, limit: Int) async throws -> KeyDetail? {
        try await link.send(.readKey)
        return try server.read(database) { $0.detail(of: key, limit: limit) }
    }

    func mutate(_ mutation: KeyMutation) async throws {
        try await link.send(.mutate)
        guard !purpose.isReadOnly else { throw DemoConsole.readOnly }
        try server.transaction(database) { try $0.apply(mutation) }
    }

    func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        try await link.send(.execute, timeout: options.timeout)
        return try server.read(database) { try DemoConsole(keyspace: $0, isReadOnly: purpose.isReadOnly).run(text) }.map { $0.finished(rowLimit: options.rowLimit) }
    }

    func listDatabases() async throws -> [String] {
        try await link.send(.listDatabases)
        return engine == .redis ? server.names : []
    }

    func useDatabase(_ name: String) async throws {
        try await link.send(.useDatabase)
        guard engine == .redis else { throw DBError.unsupported("Memcached has no databases.") }
        guard server.contains(name) else { throw DBError.server(ServerError(message: "DB index is out of range", code: "ERR")) }
        database = name
    }

    // MARK: Only for tables

    func listSchemas() async throws -> [String] {
        try await link.send(.listSchemas)
        return []
    }

    func listObjects(schema: String?) async throws -> [ObjectInfo] {
        try await link.send(.listObjects)
        return []
    }

    func describe(_ object: ObjectRef) async throws -> ObjectStructure { throw noTables }
    func browse(_ request: BrowseRequest) async throws -> ResultSet { throw noTables }
    func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount { throw noTables }
    func preview(_ changes: ChangeSet) async throws -> [String] { throw noTables }
    func apply(_ changes: ChangeSet) async throws { throw noTables }

    private var noTables: DBError { .unsupported("\(engine.displayName) has keys, not tables.") }
}
