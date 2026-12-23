import DBCore
import Foundation

/// Errors worded as each engine does.
extension SQLDialect {
    private typealias Words = (code: String, message: String)

    /// - Parameters: `sqlite` and `bigquery` are `nil` for what cannot happen there.
    private func error(postgres: (code: String, message: String, detail: String?), mysql: Words, sqlite: Words? = nil, bigquery: Words? = nil, position: Int? = nil) -> DBError {
        let own: Words? = switch self {
        case .postgres: nil
        case .mysql: mysql
        case .sqlite: sqlite
        case .bigquery: bigquery
        }
        guard let own else { return .server(ServerError(message: postgres.message, code: self == .postgres ? postgres.code : nil, detail: postgres.detail, position: position)) }
        // MySQL never says where.
        return .server(ServerError(message: own.message, code: own.code, position: self == .mysql ? nil : position))
    }

    func missingDatabase(_ name: String) -> DBError {
        guard engine.hasServers else { return .unsupported("This connection is only one database.") }
        return error(postgres: ("3D000", "database \"\(name)\" does not exist", nil), mysql: ("1049", "Unknown database '\(name)'"))
    }

    func missingTable(_ name: String, position: Int? = nil) -> DBError {
        error(postgres: ("42P01", "relation \"\(name)\" does not exist", nil), mysql: ("1146", "Table '\(name)' doesn't exist"),
              sqlite: ("SQLITE_ERROR", "no such table: \(name)"), bigquery: ("notFound", "Not found: Table \(name)"), position: position)
    }

    func missingColumn(_ name: String) -> DBError {
        error(postgres: ("42703", "column \"\(name)\" does not exist", nil), mysql: ("1054", "Unknown column '\(name)'"),
              sqlite: ("SQLITE_ERROR", "no such column: \(name)"), bigquery: ("invalidQuery", "Unrecognized name: \(name)"))
    }

    func syntaxError(near word: String, position: Int) -> DBError {
        error(postgres: ("42601", "syntax error at or near \"\(word)\"", nil), mysql: ("1064", "You have an error in your SQL syntax near '\(word)'"),
              sqlite: ("SQLITE_ERROR", "near \"\(word)\": syntax error"), bigquery: ("invalidQuery", "Syntax error: Unexpected identifier \"\(word)\""), position: position)
    }

    func readOnly(_ command: String) -> DBError {
        switch self {
        case .sqlite: .unsupported("This session is read-only, and the statement changes the database.")
        case .bigquery: .unsupported("This session only reads, and BigQuery calls this \(command.uppercased()), so it was not run.")
        case .postgres, .mysql: error(postgres: ("25006", "cannot execute \(command.uppercased()) in a read-only transaction", nil),
                                      mysql: ("1792", "Cannot execute statement in a READ ONLY transaction."))
        }
    }

    func missingValue(column: String, table: String) -> DBError {
        error(postgres: ("23502", "null value in column \"\(column)\" of relation \"\(table)\" violates not-null constraint", nil),
              mysql: ("1048", "Column '\(column)' cannot be null"), sqlite: ("SQLITE_CONSTRAINT_NOTNULL", "NOT NULL constraint failed: \(table).\(column)"))
    }

    func duplicateKey(index: IndexInfo, table: String, values: [String]) -> DBError {
        error(postgres: ("23505", "duplicate key value violates unique constraint \"\(index.name)\"",
                         "Key (\(index.columns.joined(separator: ", ")))=(\(values.joined(separator: ", "))) already exists."),
              mysql: ("1062", "Duplicate entry '\(values.joined(separator: "-"))' for key '\(index.name)'"),
              sqlite: (index.isPrimary ? "SQLITE_CONSTRAINT_PRIMARYKEY" : "SQLITE_CONSTRAINT_UNIQUE",
                       "UNIQUE constraint failed: \(index.columns.map { "\(table).\($0)" }.joined(separator: ", "))"))
    }

    func missingParent(_ foreignKey: ForeignKeyInfo, table: String) -> DBError {
        error(postgres: ("23503", "insert or update on table \"\(table)\" violates foreign key constraint \"\(foreignKey.name)\"", nil),
              mysql: ("1452", "Cannot add or update a child row: a foreign key constraint fails (`\(foreignKey.name)`)"),
              sqlite: ("SQLITE_CONSTRAINT_FOREIGNKEY", "FOREIGN KEY constraint failed"))
    }

    func stillReferenced(_ foreignKey: ForeignKeyInfo, by table: String) -> DBError {
        error(postgres: ("23503", "update or delete on table \"\(foreignKey.target.name)\" violates foreign key constraint \"\(foreignKey.name)\" on table \"\(table)\"", nil),
              mysql: ("1451", "Cannot delete or update a parent row: a foreign key constraint fails (`\(foreignKey.name)`)"),
              sqlite: ("SQLITE_CONSTRAINT_FOREIGNKEY", "FOREIGN KEY constraint failed"))
    }

    /// `2026-12-18 18:00:00+00` in Postgres; MySQL and SQLite have no time zone.
    func timestamp(_ date: Date) -> String { DemoClock.text(date) + demo.timeZoneSuffix }
}
