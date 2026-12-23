import DBCore

/// The triggers that run for each row of a restore, and can change it or write in other tables. The rows of a table that the restore creates
/// go in before its triggers, so they only matter for the ones that already exist.
struct InsertTriggers: Sendable {
    private struct Trigger {
        let name: String
        let schema: String, table: String
        /// Its table can be named without a schema.
        let isVisible: Bool
    }

    private let all: [Trigger]

    init(_ rows: [CatalogRow] = []) {
        all = rows.compactMap { row in
            guard let schema = row.text(0), let table = row.text(1), let name = row.text(2) else { return nil }
            return Trigger(name: name, schema: schema, table: table, isVisible: row.flag(3))
        }
    }

    /// - Parameter isFilled: Whether a restore puts rows in the table and does not create it, by its schema, its name, and whether the name is enough.
    /// - Returns: `nil` if none of them runs.
    func warning(_ isFilled: (_ schema: String, _ table: String, _ isVisible: Bool) -> Bool) -> String? {
        let names = all.filter { isFilled($0.schema, $0.table, $0.isVisible) }
            .map { "\($0.name.forDisplay(limit: 64)) of \("\($0.schema).\($0.table)".forDisplay(limit: 160))" }
        guard !names.isEmpty else { return nil }
        return "The triggers of the database ran for the restored rows, and could change them or write in other tables: \(names.listed())."
    }
}

extension PostgresSession {
    /// If it fails, only a warning is lost, and not the transaction that may be open.
    func insertTriggers(on connection: PostgresConnection) async throws -> InsertTriggers {
        // It has neither triggers nor savepoints.
        guard server.family != .redshift else { return InsertTriggers() }
        do {
            let results = try await protectingTransaction(on: connection) { try await run(CatalogQueries.insertTriggers, on: connection) }
            return InsertTriggers(results.first?.rows.map(CatalogRow.init) ?? [])
        } catch DBError.server {
            return InsertTriggers()
        }
    }
}
