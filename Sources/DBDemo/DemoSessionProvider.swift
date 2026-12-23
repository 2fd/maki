import DBCore
import Foundation
import Synchronization

/// Sessions over invented data held in memory. Nothing here opens a network connection.
///
/// The data is the same on every run. Sessions of one connection share it, so changes survive a reconnection and last as
/// long as the provider. Redis and Memcached sessions are `KeyValueSession`.
public final class DemoSessionProvider: SessionProviding {
    private struct ServerKey: Hashable {
        let connection: UUID, engine: Engine, database: String?
    }

    private enum Server {
        case sql(DemoServer<DemoDatabase>)
        case documents(DemoServer<DemoDocumentStore>)
        case keys(DemoServer<DemoKeyspace>)
    }

    private let currentBehavior: Mutex<DemoBehavior>
    private let servers = Mutex<[ServerKey: Server]>([:])

    public init(behavior: DemoBehavior = DemoBehavior()) { currentBehavior = Mutex(behavior) }

    /// Changes also apply to the sessions that are already open, from their next call.
    public var behavior: DemoBehavior {
        get { currentBehavior.withLock { $0 } }
        set { currentBehavior.withLock { $0 = newValue } }
    }

    public func openSession(for config: ConnectionConfig, purpose: SessionPurpose) async throws -> any DatabaseSession {
        let link = DemoLink { [self] in behavior }
        try await link.send(.connect)
        return switch server(for: config) {
        case .sql(let server): Self.sqlSession(config, purpose, link, server)
        case .documents(let server): DemoMongoSession(purpose: purpose, link: link, server: server)
        case .keys(let server): DemoKeyValueSession(engine: config.engine, purpose: purpose, link: link, server: server)
        }
    }

    /// Only BigQuery can say what a statement will cost.
    private static func sqlSession(_ config: ConnectionConfig, _ purpose: SessionPurpose, _ link: DemoLink, _ server: DemoServer<DemoDatabase>) -> any DatabaseSession {
        let session = DemoSQLSession(config, purpose: purpose, link: link, server: server)
        return config.engine == .bigquery ? DemoWarehouseSession(session, config) : session
    }

    private func server(for config: ConnectionConfig) -> Server {
        let key = ServerKey(connection: config.id, engine: config.engine, database: config.database)
        return servers.withLock { servers in
            if let server = servers[key] { return server }
            let server = Self.makeServer(engine: config.engine, database: config.database)
            servers[key] = server
            return server
        }
    }

    /// The database named in the connection has the data. The others are empty, for empty states.
    private static func makeServer(engine: Engine, database: String?) -> Server {
        switch engine {
        case .postgres: .sql(DemoServer(home: database ?? "shop", data: DemoShop.database(.postgres), empty: ["postgres"], DemoDatabase(dialect: .postgres)))
        case .mysql: .sql(DemoServer(home: database ?? "shop", data: DemoShop.database(.mysql), empty: ["scratch"], DemoDatabase(dialect: .mysql)))
        case .sqlite: .sql(DemoServer(home: "main", data: DemoShop.database(.sqlite), empty: [], DemoDatabase(dialect: .sqlite)))
        case .bigquery: .sql(DemoServer(home: "example-project", data: DemoShop.database(.bigquery), empty: [], DemoDatabase(dialect: .bigquery)))
        case .mongodb: .documents(DemoServer(home: database ?? "shop", data: DemoCollections.store(), empty: ["scratch"], DemoDocumentStore()))
        case .redis: .keys(DemoServer(home: database ?? "0", data: DemoKeys.redis(), empty: (0..<16).map(String.init), DemoKeyspace(engine: .redis)))
        case .memcached: .keys(DemoServer(home: "", data: DemoKeys.memcached(), empty: [], DemoKeyspace(engine: .memcached)))
        }
    }
}
