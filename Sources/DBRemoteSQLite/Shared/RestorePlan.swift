import DBCore
import DBSQLite

/// What has to go away before a file is restored in the place of what exists (DMP-8).
///
/// The local driver turns the foreign keys and the triggers off for this. A service may not let anybody do that, and then dropping a table
/// also takes away the rows of others that point to it. So everything goes away before the first statement of the file, the tables that point
/// to others first, and what would reach a table that the file does not have is refused.
enum RestorePlan {
    private struct Existing {
        var tables: [String: String] = [:], views: [String: String] = [:]
        /// With the table of each one.
        var indexes: [String: (name: String, table: String)] = [:], triggers: [String: (name: String, table: String)] = [:]
    }

    static func removals(for contents: RestoreScript.Contents, from database: any SQLiteReading, isHidden: (String) -> Bool,
                         foreignKeys: (String) -> String) async throws -> [String] {
        let existing = try await existing(in: database)
        let made = contents.relations
        let dropped = Set(existing.tables.keys.filter(made.contains)), emptied = Set(contents.filled.map(\.folded).filter { existing.tables[$0] != nil })
        let changed = dropped.union(emptied)
        var statements = existing.views.filter { made.contains($0.key) }.map(\.value).sorted().map { "DROP VIEW \($0.asIdentifier)" }

        if let table = emptied.sorted().first(where: { name in existing.triggers.values.contains { $0.table == name } }) {
            throw DBError.unsupported("The file only has rows for “\((existing.tables[table] ?? table).printable())”, whose triggers would run when its rows are deleted. "
                + "Restore without replacing, or drop the triggers first. Nothing was changed.")
        }
        for creation in contents.creations {
            let name = creation.name.folded
            switch creation.kind {
            case .index: if let old = existing.indexes[name], !dropped.contains(old.table) { statements.append("DROP INDEX \(old.name.asIdentifier)") }
            case .trigger:
                // The ones of a table or a view go away with it.
                if let old = existing.triggers[name], !dropped.contains(old.table), !made.contains(old.table) { statements.append("DROP TRIGGER \(old.name.asIdentifier)") }
            case .table, .view: break
            }
        }
        guard !changed.isEmpty else { return statements }

        let candidates = existing.tables.filter { !isHidden($0.value) && !$0.key.hasPrefix("sqlite_") }.sorted { $0.key < $1.key }
        let lists = try await database.read(candidates.map { foreignKeys($0.value) })
        guard lists.count == candidates.count else { throw DBError.protocolViolation("The database did not say its foreign keys.") }
        var parents: [String: Set<String>] = [:]
        for (table, list) in zip(candidates, lists) {
            guard let column = list.columns.firstIndex(where: { $0.name == "table" }) else { continue }
            parents[table.key] = Set(list.rows.compactMap { $0[column].displayText?.folded })
        }
        if let outside = candidates.first(where: { !changed.contains($0.key) && !changed.isDisjoint(with: parents[$0.key] ?? []) }) {
            let reached = (parents[outside.key] ?? []).intersection(changed).sorted().compactMap { existing.tables[$0] }
            throw DBError.unsupported("“\(outside.value.printable())” is not in the file and points to \(quotedList(reached)), so replacing it could delete or change rows of "
                + "“\(outside.value.printable())”. Nothing was changed.")
        }

        // The ones that nobody else needs first. In a circle, any order is the same.
        var left = changed
        while !left.isEmpty {
            let table = left.sorted().first { name in !left.contains { $0 != name && parents[$0]?.contains(name) == true } } ?? left.sorted()[0]
            left.remove(table)
            let name = (existing.tables[table] ?? table).asIdentifier
            statements.append(dropped.contains(table) ? "DROP TABLE \(name)" : "DELETE FROM \(name)")
        }
        return statements
    }

    /// The rows of a copy already have what these did when somebody wrote them, and a service has no way to keep them from doing it again.
    /// - Returns: `nil` if none of them runs.
    static func warningOfTriggers(for contents: RestoreScript.Contents, in database: any SQLiteReading) async throws -> String? {
        guard !contents.filled.isEmpty else { return nil }
        let filled = Set(contents.filled.map(\.folded)), rows = try await database.read([SQLiteTrigger.query]).first?.rows ?? []
        let names = rows.compactMap(SQLiteTrigger.init).filter { $0.actsOnInsert && filled.contains($0.table.folded) }.map { "\($0.name) of \($0.table)" }
        guard !names.isEmpty else { return nil }
        return "The triggers of the database ran for the restored rows, and could change them or write in other tables: \(quotedList(names))."
    }

    private static func existing(in database: any SQLiteReading) async throws -> Existing {
        var existing = Existing()
        for row in try await database.read(["SELECT type, name, tbl_name FROM sqlite_schema WHERE sql IS NOT NULL"]).first?.rows ?? [] {
            guard row.count == 3, let type = row[0].displayText, let name = row[1].displayText, let table = row[2].displayText?.folded else { continue }
            switch type {
            case "table": existing.tables[name.folded] = name
            case "view": existing.views[name.folded] = name
            case "index": existing.indexes[name.folded] = (name, table)
            case "trigger": existing.triggers[name.folded] = (name, table)
            default: break
            }
        }
        return existing
    }
}
