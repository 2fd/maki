import DBCore
import DBSQLite

/// Statements that fail on purpose, to undo a group of changes that the server runs in one go (DAT-5). Their error says why, because it has the
/// path that `json_extract` could not read.
enum RowGuard {
    /// For the place after a change. It fails if the change did not touch exactly one row.
    static func afterChange(_ number: Int) -> String {
        "SELECT CASE WHEN changes() = 1 THEN 1 ELSE json_extract('{}', 'changed-' || changes() || '-in-\(number)') END"
    }

    /// Tells a table from another one with its name: the one that a migration makes again has other numbers for its rows.
    static func mark(of table: String) -> String {
        "SELECT rowid || '-' || rootpage FROM sqlite_schema WHERE type = 'table' AND lower(name) = lower(\(SQLiteLiteral.text(table)))"
    }

    /// It fails if the table is not the one with this mark.
    static func sameTable(_ table: String, mark: String) -> String {
        "SELECT CASE WHEN (\(self.mark(of: table))) IS \(SQLiteLiteral.text(mark)) THEN 1 ELSE json_extract('{}', 'other-table') END"
    }

    static let otherTable = DBError.conflict("The table changed since its rows were read, and its rows may have other numbers now. Reload it before saving. Nothing was changed.")

    /// What the error of one of these statements means. `nil` for any other error.
    static func conflict(in message: String, of total: Int) -> DBError? {
        if message.contains("'other-table'") { return otherTable }
        guard let match = message.firstMatch(of: /'changed-(\d+)-in-(\d+)'/) else { return nil }
        return conflict(change: String(match.2), rows: String(match.1), of: total)
    }

    private static func conflict(change: String, rows: String, of total: Int) -> DBError {
        .conflict("Change \(change) of \(total) matched \(rows) rows instead of one: the row changed or was deleted meanwhile. Nothing was changed.")
    }
}

extension ChangeSet {
    /// Its rows are only known by the number that SQLite gives them. See `SQLiteCatalog`.
    var usesRowNumbers: Bool {
        let numbers = Set(columns.filter(\.isRowNumber).map(\.name))
        return changes.contains { change in
            switch change {
            case .update(let identity, _), .delete(let identity), .replaceDocument(let identity, _): !numbers.isDisjoint(with: identity.keys)
            case .insert, .insertDocument: false
            }
        }
    }
}

extension ColumnInfo {
    /// Also a key of the table with this name, for which the check does no harm.
    var isRowNumber: Bool { isPrimaryKey && isGenerated && SQLiteRowID.names.contains(name.folded) }
}
