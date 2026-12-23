import DBCore
import Foundation

/// A small SQL database in memory. A value type: a transaction is a copy that replaces the original when it succeeds.
struct DemoDatabase: Sendable {
    let dialect: SQLDialect
    var tables: [DemoTable] = []
    var random = SeededGenerator(seed: 7)

    func query(_ table: DemoTable) -> RowQuery {
        RowQuery(columns: table.columnInfos, ignoresCase: dialect == .mysql, sortsNullFirst: dialect == .mysql)
    }

    func index(of object: ObjectRef) throws -> Int {
        guard let index = index(schema: object.schema, name: object.name) else { throw dialect.missingTable(object.qualifiedName) }
        return index
    }

    func index(schema: String?, name: String) -> Int? {
        tables.firstIndex { $0.ref.name == name && (dialect == .mysql || $0.ref.schema == schema ?? "public") }
    }

    func rows(of table: DemoTable) -> [ResultRow] { table.view?.rows(self) ?? table.rows }

    // MARK: Structure

    var schemas: [String] { Set(tables.compactMap(\.ref.schema)).union(dialect == .postgres ? ["public"] : []).sorted() }

    func objects(schema: String?) -> [ObjectInfo] {
        tables
            .filter { schema == nil || $0.ref.schema == schema }
            .map { table in
                let count = rows(of: table).count
                let isStored = table.ref.kind != .view
                return ObjectInfo(ref: table.ref, estimatedRows: isStored ? count : nil,
                                  sizeBytes: isStored ? 16_384 + count * table.columns.count * 24 : nil, comment: table.comment)
            }
            .sorted { $0.ref.qualifiedName < $1.ref.qualifiedName }
    }

    func structure(of object: ObjectRef) throws -> ObjectStructure {
        let table = tables[try index(of: object)]
        return ObjectStructure(ref: table.ref, columns: table.columnInfos, indexes: table.indexes, foreignKeys: table.foreignKeys,
                               ddl: DemoDDL(dialect: dialect).statement(for: table))
    }

    // MARK: Rows

    func browse(_ request: BrowseRequest) throws -> ResultSet {
        let table = tables[try index(of: request.object)]
        for order in request.sort { try check(order.column, in: table) }
        let matching = try rows(of: table, filter: request.filter, sort: request.sort)
        return ResultSet(columns: table.resultColumns, rows: Array(matching.dropFirst(max(0, request.offset)).prefix(max(0, request.limit))))
    }

    func count(_ object: ObjectRef, filter: RowFilter) throws -> RowCount {
        RowCount(value: try rows(of: tables[try index(of: object)], filter: filter, sort: []).count, isEstimate: false)
    }

    private func rows(of table: DemoTable, filter: RowFilter, sort: [DBCore.SortOrder]) throws -> [ResultRow] {
        // The builder rejects the same mistakes here as in a real driver: a word for a number, an empty list, an open quote.
        let sql = try SQLBuilder(dialect: dialect).count(table.ref, filter: filter, columns: table.columnInfos)
        switch filter {
        case .none: break
        case .conditions(let conditions, _):
            for condition in conditions where condition.isEnabled { try check(condition.column, in: table) }
        case .raw:
            guard !sql.contains(" WHERE ") else { throw DBError.unsupported("The demo database cannot evaluate a WHERE clause. Use the column filters.") }
        }
        let rows = rows(of: table)
        return query(table).positions(in: rows, filter: filter, sort: sort).map { rows[$0] }
    }

    func check(_ column: String, in table: DemoTable) throws {
        guard table.position(of: column) != nil else { throw dialect.missingColumn(column) }
    }
}
