import DBCore
import Foundation

extension DemoDatabase {
    /// Call it on a copy: after an error the database keeps the changes made so far.
    mutating func apply(_ changes: ChangeSet) throws {
        // Same checks as in a real driver, such as an update without a key.
        _ = try SQLBuilder(dialect: dialect).statements(for: changes)
        let table = try index(of: changes.object)
        guard tables[table].view == nil else { throw DBError.unsupported("Views cannot be edited.") }
        for change in changes.changes {
            switch change {
            case .insert(let values):
                try insert(values, into: table)
            case .update(let identity, let values):
                let row = try onlyRow(with: identity, in: table)
                var updated = tables[table].rows[row]
                try assign(values, to: &updated, in: table)
                try checkIsUnreferenced(tables[table].rows[row], of: table, unlessKeptBy: updated)
                try checkConstraints(updated, at: row, in: table)
                tables[table].rows[row] = updated
            case .delete(let identity):
                try delete(at: try onlyRow(with: identity, in: table), from: table)
            case .insertDocument, .replaceDocument:
                throw DBError.unsupported("SQL tables do not store documents.")
            }
        }
    }

    /// DAT-5
    private func onlyRow(with identity: [String: DBValue], in table: Int) throws -> Int {
        let matching = try positions(in: table, where: identity)
        guard matching.count == 1, let row = matching.first else {
            throw DBError.conflict("The change affects \(matching.count) rows instead of one. Nothing was saved. Refresh and try again.")
        }
        return row
    }

    private func positions(in table: Int, where values: [String: DBValue]) throws -> [Int] {
        let target = tables[table], query = query(target)
        let terms = try values.map { name, value in
            guard let position = target.position(of: name) else { throw dialect.missingColumn(name) }
            return (position, target.columns[position].info, value)
        }
        return target.rows.indices.filter { row in terms.allSatisfy { query.isEqual(target.rows[row][$0.0], $0.2, in: $0.1) } }
    }

    private mutating func insert(_ values: [String: DBValue], into table: Int) throws {
        var row: ResultRow = []
        for column in tables[table].columns {
            switch column.fallback {
            case .identity? where values[column.info.name] == nil:
                tables[table].lastIdentity += 1
                row.append(.int(tables[table].lastIdentity))
            case .now?: row.append(dialect.stored(.temporal(dialect.timestamp(DemoClock.now))))
            case .uuid?: row.append(.text(random.uuid()))
            case .value(let value)?: row.append(dialect.stored(value))
            case .identity?, nil: row.append(.null)
            }
        }
        try assign(values, to: &row, in: table)
        try checkConstraints(row, at: nil, in: table)
        tables[table].rows.append(row)
    }

    private func assign(_ values: [String: DBValue], to row: inout ResultRow, in table: Int) throws {
        for (name, value) in values {
            guard let position = tables[table].position(of: name) else { throw dialect.missingColumn(name) }
            // Text reaches typed columns when the editor could not tell the type. The server converts it or fails.
            if case .text(let text) = value { row[position] = try ValueParser.parse(text, for: tables[table].columns[position].info, dialect: dialect) } else { row[position] = value }
        }
    }

    // MARK: Constraints

    private func checkConstraints(_ row: ResultRow, at position: Int?, in table: Int) throws {
        let target = tables[table]
        for (value, column) in zip(row, target.columns) where value.isNull && !column.info.isNullable {
            throw dialect.missingValue(column: column.info.name, table: target.ref.name)
        }
        for index in target.indexes where index.isUnique {
            let key = values(of: index.columns, in: row, of: target)
            guard !key.values.contains(.null) else { continue }
            if try positions(in: table, where: key).contains(where: { $0 != position }) {
                throw dialect.duplicateKey(index: index, table: target.ref.name, values: index.columns.map { key[$0]?.displayText ?? "NULL" })
            }
        }
        for foreignKey in target.foreignKeys {
            let source = values(of: foreignKey.columns, in: row, of: target)
            guard !source.values.contains(.null) else { continue }
            let parent = try index(of: foreignKey.target)
            let key = Dictionary(zip(foreignKey.targetColumns, foreignKey.columns.map { source[$0] ?? .null })) { first, _ in first }
            if try positions(in: parent, where: key).isEmpty { throw dialect.missingParent(foreignKey, table: target.ref.name) }
        }
    }

    private func values(of columns: [String], in row: ResultRow, of table: DemoTable) -> [String: DBValue] {
        Dictionary(columns.map { ($0, table.position(of: $0).map { row[$0] } ?? .null) }) { first, _ in first }
    }

    private struct Reference {
        let table: Int, foreignKey: ForeignKeyInfo
        /// The first row that points to the parent.
        let row: Int
    }

    /// Foreign keys with at least one row that points to `row`.
    private func references(to row: ResultRow, of table: Int) throws -> [Reference] {
        let target = tables[table]
        return try tables.indices.flatMap { child in
            try tables[child].foreignKeys.filter { $0.target == target.ref }.compactMap { foreignKey in
                let parentKey = values(of: foreignKey.targetColumns, in: row, of: target)
                let key = Dictionary(zip(foreignKey.columns, foreignKey.targetColumns.map { parentKey[$0] ?? .null })) { first, _ in first }
                return try positions(in: child, where: key).first.map { Reference(table: child, foreignKey: foreignKey, row: $0) }
            }
        }
    }

    private func checkIsUnreferenced(_ row: ResultRow, of table: Int, unlessKeptBy updated: ResultRow) throws {
        for reference in try references(to: row, of: table) {
            let columns = reference.foreignKey.targetColumns
            if values(of: columns, in: row, of: tables[table]) != values(of: columns, in: updated, of: tables[table]) {
                throw dialect.stillReferenced(reference.foreignKey, by: tables[reference.table].ref.name)
            }
        }
    }

    private mutating func delete(at position: Int, from table: Int) throws {
        // Looked up again after each delete, because positions move.
        while let reference = try references(to: tables[table].rows[position], of: table).first {
            guard reference.foreignKey.onDelete == "CASCADE" else {
                throw dialect.stillReferenced(reference.foreignKey, by: tables[reference.table].ref.name)
            }
            try delete(at: reference.row, from: reference.table)
        }
        tables[table].rows.remove(at: position)
    }
}
