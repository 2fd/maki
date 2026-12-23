import DBCore
import DBDemo
import Foundation
import Testing

func config(_ engine: Engine, database: String? = nil) -> ConnectionConfig {
    switch engine {
    case .sqlite: ConnectionConfig(name: "Test", engine: engine, service: .file(SQLiteFile(path: "/shop.db")))
    case .bigquery: ConnectionConfig(name: "Test", engine: engine, service: .bigQuery(BigQueryProject(project: "example-project", dataset: "shop")), limits: QueryLimits(bytesPerQuery: 1 << 40))
    case .postgres, .mysql, .redis, .memcached, .mongodb:
        ConnectionConfig(name: "Test", engine: engine, hosts: [HostPort(host: "localhost", port: engine.defaultPort ?? 0)], database: database)
    }
}

func open(_ engine: Engine, readOnly: Bool = false, behavior: DemoBehavior = DemoBehavior()) async throws -> any DatabaseSession {
    try await DemoSessionProvider(behavior: behavior).openSession(for: config(engine), purpose: .interactive(readOnly: readOnly))
}

func openKeys(_ engine: Engine, readOnly: Bool = false) async throws -> any KeyValueSession {
    try #require(try await open(engine, readOnly: readOnly) as? any KeyValueSession)
}

func table(_ name: String, _ engine: Engine = .postgres) -> ObjectRef { ObjectRef(schema: engine == .postgres ? "public" : engine == .bigquery ? "shop" : nil, name: name) }

extension ResultSet {
    func values(_ column: String) throws -> [DBValue] {
        let index = try #require(columns.firstIndex { $0.name == column })
        return rows.map { $0[index] }
    }

    func texts(_ column: String) throws -> [String] { try values(column).compactMap(\.displayText) }
}

/// The `DBError` thrown by `body`, or `nil` when it does not fail.
func failure(_ body: () async throws -> Void) async -> DBError? {
    do { try await body(); return nil } catch { return error as? DBError }
}

func serverCode(_ error: DBError?) -> String? {
    if case .server(let error)? = error { error.code } else { nil }
}

extension DBError {
    var isConflict: Bool { if case .conflict = self { true } else { false } }
    var isUnsupported: Bool { if case .unsupported = self { true } else { false } }
    var isSyntax: Bool { if case .syntax = self { true } else { false } }
    var isConnection: Bool { if case .connection = self { true } else { false } }
}
