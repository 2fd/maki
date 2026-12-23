import DBCore
import Foundation
import Synchronization

/// The databases of one demo connection.
final class DemoServer<Database: Sendable>: Sendable {
    let home: String
    private let databases: Mutex<[String: Database]>

    init(home: String, data: Database, empty names: [String], _ emptyDatabase: Database) {
        self.home = home
        var databases = Dictionary(names.map { ($0, emptyDatabase) }) { first, _ in first }
        databases[home] = data
        self.databases = Mutex(databases)
    }

    var names: [String] { databases.withLock { $0.keys.sorted { $0.compare($1, options: .numeric) == .orderedAscending } } }

    func contains(_ name: String) -> Bool { databases.withLock { $0[name] != nil } }

    func read<Result: Sendable>(_ name: String, _ body: (Database) throws -> Result) throws -> Result {
        guard let database = databases.withLock({ $0[name] }) else { throw DBError.connection("The database is not available.") }
        return try body(database)
    }

    /// Nothing changes when `body` throws.
    func transaction(_ name: String, _ body: (inout Database) throws -> Void) throws {
        try databases.withLock { databases in
            guard var database = databases[name] else { throw DBError.connection("The database is not available.") }
            try body(&database)
            databases[name] = database
        }
    }
}
