import DBCore
import Foundation

/// Errors worded as PostgreSQL and MySQL do.
extension SQLDialect {
    private func error(postgres: (code: String, message: String, detail: String?), mysql: (code: String, message: String), position: Int? = nil) -> DBError {
        switch self {
        case .postgres: .server(ServerError(message: postgres.message, code: postgres.code, detail: postgres.detail, position: position))
        case .mysql: .server(ServerError(message: mysql.message, code: mysql.code))
        }
    }

    func missingDatabase(_ name: String) -> DBError {
        error(postgres: ("3D000", "database \"\(name)\" does not exist", nil), mysql: ("1049", "Unknown database '\(name)'"))
    }

    func missingTable(_ name: String, position: Int? = nil) -> DBError {
        error(postgres: ("42P01", "relation \"\(name)\" does not exist", nil), mysql: ("1146", "Table '\(name)' doesn't exist"), position: position)
    }

    func missingColumn(_ name: String) -> DBError {
        error(postgres: ("42703", "column \"\(name)\" does not exist", nil), mysql: ("1054", "Unknown column '\(name)'"))
    }

    func syntaxError(near word: String, position: Int) -> DBError {
        error(postgres: ("42601", "syntax error at or near \"\(word)\"", nil),
              mysql: ("1064", "You have an error in your SQL syntax near '\(word)'"), position: position)
    }

    func readOnly(_ command: String) -> DBError {
        error(postgres: ("25006", "cannot execute \(command.uppercased()) in a read-only transaction", nil),
              mysql: ("1792", "Cannot execute statement in a READ ONLY transaction."))
    }

    func missingValue(column: String, table: String) -> DBError {
        error(postgres: ("23502", "null value in column \"\(column)\" of relation \"\(table)\" violates not-null constraint", nil),
              mysql: ("1048", "Column '\(column)' cannot be null"))
    }

    func duplicateKey(index: IndexInfo, values: [String]) -> DBError {
        error(postgres: ("23505", "duplicate key value violates unique constraint \"\(index.name)\"",
                         "Key (\(index.columns.joined(separator: ", ")))=(\(values.joined(separator: ", "))) already exists."),
              mysql: ("1062", "Duplicate entry '\(values.joined(separator: "-"))' for key '\(index.name)'"))
    }

    func missingParent(_ foreignKey: ForeignKeyInfo, table: String) -> DBError {
        error(postgres: ("23503", "insert or update on table \"\(table)\" violates foreign key constraint \"\(foreignKey.name)\"", nil),
              mysql: ("1452", "Cannot add or update a child row: a foreign key constraint fails (`\(foreignKey.name)`)"))
    }

    func stillReferenced(_ foreignKey: ForeignKeyInfo, by table: String) -> DBError {
        error(postgres: ("23503", "update or delete on table \"\(foreignKey.target.name)\" violates foreign key constraint \"\(foreignKey.name)\" on table \"\(table)\"", nil),
              mysql: ("1451", "Cannot delete or update a parent row: a foreign key constraint fails (`\(foreignKey.name)`)"))
    }

    /// `2026-12-18 18:00:00+00` in Postgres; MySQL has no time zone.
    func timestamp(_ date: Date) -> String { DemoClock.text(date) + (self == .postgres ? "+00" : "") }
}
