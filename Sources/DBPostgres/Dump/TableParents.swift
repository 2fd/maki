import DBCore

/// The partitioned tables of a database, by their partitions at any depth. `pg_dump` can send the rows of a partition to the whole table, and
/// does it by itself when the target could divide them in another way.
struct TableParents: Sendable {
    private var all: [TableName: Set<TableName>] = [:]

    init(_ rows: [CatalogRow] = []) {
        for row in rows {
            guard let schema = row.text(0), let partition = row.text(1), let parentSchema = row.text(2), let parent = row.text(3) else { continue }
            all[TableName(schema: schema, name: partition), default: []].insert(TableName(schema: parentSchema, name: parent))
        }
    }

    /// The ones that this one is part of.
    func of(_ table: TableName) -> Set<TableName> { all[table] ?? [] }
}

extension PostgresSession {
    /// Without them, a restore refuses the rows of these tables.
    func tableParents(on connection: PostgresConnection) async throws -> TableParents {
        do {
            return TableParents(try await run(CatalogQueries.tableParents, on: connection).first?.rows.map(CatalogRow.init) ?? [])
        } catch DBError.server {
            return TableParents()
        }
    }
}
