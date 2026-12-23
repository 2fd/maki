import DBCore
import DBSQLite

/// What a session with one database of SQLite in a service has, whatever the way to it is.
protocol RemoteSession: DatabaseSession, SQLiteReading {
    /// Without the tables of the service.
    var catalog: SQLiteCatalog { get async }
}

extension RemoteSession {
    nonisolated var engine: Engine { .sqlite }
    /// The only one has no name that matters.
    nonisolated var currentDatabase: String? { nil }
    nonisolated func listDatabases() async throws -> [String] { [] }
    nonisolated func listSchemas() async throws -> [String] { [] }
    nonisolated func useDatabase(_ name: String) async throws { throw DBError.unsupported("This connection is only one database.") }
    nonisolated func describe(_ object: ObjectRef) async throws -> ObjectStructure { try await catalog.structure(of: object) }
    nonisolated func preview(_ changes: ChangeSet) async throws -> [String] { try SQLBuilder(dialect: .sqlite).statements(for: changes) }

    nonisolated var isInteractive: Bool { if case .interactive = purpose { true } else { false } }
}

extension [ResultSet] {
    /// The number of a `COUNT(*)`.
    func total() throws -> RowCount {
        guard case .int(let number)? = first?.rows.first?.first else { throw DBError.protocolViolation("The database did not count the rows.") }
        return RowCount(value: Int(Swift.max(0, number)), isEstimate: false)
    }
}
