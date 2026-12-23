import DBCore
import Dispatch
import Foundation

public struct SavedQuery: Sendable, Hashable, Identifiable {
    public var id: UUID
    /// `nil` offers the query in every connection of its engine.
    public var connectionID: UUID?
    public var engine: Engine
    public var name: String
    public var text: String
    public internal(set) var updatedAt: Date

    public init(id: UUID = UUID(), connectionID: UUID?, engine: Engine, name: String, text: String) {
        self.id = id
        self.connectionID = connectionID
        self.engine = engine
        self.name = name
        self.text = text
        updatedAt = .now
    }
}

/// Queries the user saved. The text is kept exactly as written, secrets included, in a file only the user can read.
public actor SavedQueriesStore {
    private let url: URL
    private var opened: SQLiteConnection?
    private let queue = DispatchSerialQueue(label: "\(AppIdentity.bundleIdentifier).saved-queries", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Uses the same file as `HistoryStore`. It is opened on first use.
    public init(url: URL = StoreDatabase.defaultURL) { self.url = url }

    /// The queries of one connection and the shared ones of its engine, by name.
    public func queries(for connectionID: UUID, engine: Engine) throws -> [SavedQuery] {
        try database().query("""
            SELECT id, connection_id, engine, name, text, updated_at FROM saved_queries
            WHERE connection_id = ? OR (connection_id IS NULL AND engine = ?)
            """, [SQLiteValue(connectionID), .text(engine.rawValue)], Self.query(from:))
            .compactMap(\.self)
            .sorted { first, second in
                let order = first.name.localizedStandardCompare(second.name)
                return order == .orderedSame ? first.id.uuidString < second.id.uuidString : order == .orderedAscending
            }
    }

    /// Adds the query, or replaces the one with the same id. Returns it with its new date.
    @discardableResult
    public func save(_ query: SavedQuery) throws -> SavedQuery {
        var query = query
        query.updatedAt = .now
        let database = try database()
        let replacesText = try !database.query("SELECT 1 FROM saved_queries WHERE id = ? AND text <> ?", [SQLiteValue(query.id), .text(query.text)]) { _ in }.isEmpty
        try database.run("""
            INSERT INTO saved_queries (id, connection_id, engine, name, text, updated_at) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET connection_id = excluded.connection_id, engine = excluded.engine, name = excluded.name,
                text = excluded.text, updated_at = excluded.updated_at
            """, [SQLiteValue(query.id), SQLiteValue(query.connectionID), .text(query.engine.rawValue), .text(query.name), .text(query.text),
                  .real(query.updatedAt.timeIntervalSinceReferenceDate)])
        if replacesText { try database.discardLog() }
        return query
    }

    public func delete(_ id: SavedQuery.ID) throws {
        let database = try database()
        try database.run("DELETE FROM saved_queries WHERE id = ?", [SQLiteValue(id)])
        try database.discardLog()
    }

    /// For when a connection is deleted: nothing else would show its queries again.
    public func deleteAll(connectionID: UUID) throws {
        let database = try database()
        try database.run("DELETE FROM saved_queries WHERE connection_id = ?", [SQLiteValue(connectionID)])
        try database.discardLog()
    }

    private func database() throws -> SQLiteConnection {
        if let opened {
            opened.finishDiscardingLog()
            return opened
        }
        let connection = try StoreDatabase.open(at: url)
        opened = connection
        return connection
    }

    /// `nil` for a row that this app could not have written.
    private static func query(from row: SQLiteRow) -> SavedQuery? {
        guard let id = row.text(0).flatMap(UUID.init(uuidString:)), let engine = row.text(2).flatMap(Engine.init(rawValue:)),
              let name = row.text(3), let text = row.text(4), let updatedAt = row.real(5), updatedAt.isFinite else { return nil }
        var query = SavedQuery(id: id, connectionID: row.text(1).flatMap(UUID.init(uuidString:)), engine: engine, name: name, text: text)
        query.updatedAt = Date(timeIntervalSinceReferenceDate: updatedAt)
        return query
    }
}
