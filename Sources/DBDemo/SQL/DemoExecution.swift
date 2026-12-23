import DBCore
import Foundation

/// Answers SQL text. It understands a few statements; the rest get a sample result with a notice that says so.
struct DemoExecution {
    let database: DemoDatabase
    let place: DemoPlace
    let isReadOnly: Bool

    private var traits: DemoTraits { database.dialect.demo }

    func run(_ text: String) throws -> [ResultSet] {
        let statements = DemoStatement.split(text)
        guard !isReadOnly || statements.count <= 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
        // D1 looks at all of them before it runs the first one.
        if !isReadOnly { for statement in statements { try place.check(statement) } }
        return try statements.map(run)
    }

    private func run(_ statement: DemoStatement) throws -> ResultSet {
        let command = statement.command
        if traits.reads.contains(command) {
            var result = try command == "explain" ? plan : read(statement)
            if traits.hasCommandTags { result.commandTag = command == "explain" ? "EXPLAIN" : "SELECT \(result.rows.count)" }
            return result
        }
        guard traits.writes.contains(command) else {
            let word = command.isEmpty ? String(statement.text.prefix(1)) : String(statement.text.prefix(command.count))
            throw database.dialect.syntaxError(near: word, position: statement.offset)
        }
        guard !isReadOnly else { throw database.dialect.readOnly(command) }
        let changesRows = ["insert", "update", "delete", "merge", "replace"].contains(command)
        // Only PostgreSQL has the zero, which was the number of a row.
        let count = command == "insert" && database.dialect == .postgres ? " 0 1" : changesRows ? " 1" : ""
        return ResultSet(affectedRows: changesRows ? 1 : nil, commandTag: database.dialect == .sqlite ? "OK" : command.uppercased() + count,
                         notices: ["Demo data: the statement was accepted but nothing changed."], rowsRead: changesRows ? 1 : 0)
    }

    // MARK: Reads

    private func read(_ statement: DemoStatement) throws -> ResultSet {
        let text = statement.text
        if text.wholeMatch(of: /(?i)select\s+(sqlite_)?version\s*\(\s*\)/) != nil {
            let info = ServerInfo.demo(database.dialect.engine)
            return ResultSet(columns: [ResultColumn(name: "version", typeName: "text", kind: .text)], rows: [[.text("\(info.product) \(info.version)")]], rowsRead: 0)
        }
        guard let source = text.firstMatch(of: /(?i)\bfrom\s+(["`\w][\w."`-]*)/) else {
            return ResultSet(columns: [ResultColumn(name: "sample", typeName: typeName(.integer), kind: .integer)], rows: [[.int(1)]], notices: [Self.sampleNotice], rowsRead: 0)
        }
        let table = try table(named: source.1, in: statement)
        let rows = database.rows(of: table)

        if text.wholeMatch(of: /(?i)select\s+count\s*\(\s*\*\s*\)\s+from\s+\S+/) != nil {
            return ResultSet(columns: [ResultColumn(name: "count", typeName: typeName(.bigInteger), kind: .integer)], rows: [[.int(Int64(rows.count))]], rowsRead: rows.count)
        }
        if table.ref.name == "orders", text.firstMatch(of: /(?i)\bgroup\s+by\s+status\b/) != nil { return ordersByStatus(rows, statusColumn: table.resultColumns[3]) }
        if let match = text.wholeMatch(of: /(?i)select\s+\*\s+from\s+\S+(?:\s+limit\s+(\d+))?/) {
            let chosen = Array(rows.prefix(match.1.flatMap { Int($0) } ?? .max))
            return ResultSet(columns: table.resultColumns, rows: chosen, rowsRead: chosen.count)
        }
        return ResultSet(columns: table.resultColumns, rows: Array(rows.prefix(50)), notices: [Self.sampleNotice], rowsRead: rows.count)
    }

    private func typeName(_ type: DemoType) -> String { type.name(in: database.dialect) }

    private static let sampleNotice = "Demo data: this is a sample result. The query was not evaluated."

    private func table(named name: Substring, in statement: DemoStatement) throws -> DemoTable {
        let parts = name.split(separator: ".").map { $0.filter { $0 != "\"" && $0 != "`" } }
        guard let last = parts.last, let index = database.index(schema: parts.dropLast().last, name: last) else {
            let position = statement.offset + statement.text.utf16.distance(from: statement.text.startIndex, to: name.startIndex)
            throw database.dialect.missingTable(parts.joined(separator: "."), position: position)
        }
        return database.tables[index]
    }

    private func ordersByStatus(_ orders: [ResultRow], statusColumn: ResultColumn) -> ResultSet {
        let groups = Dictionary(grouping: orders) { $0[3] }
        let rows: [(revenue: Decimal, row: ResultRow)] = DemoShop.statuses.compactMap { status in
            guard let group = groups[.text(status)] else { return nil }
            let revenue = DemoShop.sum(group.map { $0[4] })
            return (revenue, [.text(status), .int(Int64(group.count)), database.dialect.stored(DemoShop.money(revenue))])
        }
        return ResultSet(columns: [statusColumn,
                                   ResultColumn(name: "orders", typeName: typeName(.bigInteger), kind: .integer),
                                   ResultColumn(name: "revenue", typeName: database.dialect == .postgres ? "numeric" : typeName(.decimal(38, 2)), kind: .decimal)],
                         rows: rows.sorted { $0.revenue > $1.revenue }.map(\.row), rowsRead: orders.count)
    }

    private var plan: ResultSet {
        guard database.dialect != .sqlite else {
            let steps = ["SCAN orders USING INDEX orders_status_placed_at_idx", "USE TEMP B-TREE FOR ORDER BY"]
            return ResultSet(columns: ["id", "parent", "notused"].map { ResultColumn(name: $0, kind: .integer) } + [ResultColumn(name: "detail", kind: .text)],
                             rows: steps.enumerated().map { [.int(Int64(7 + 23 * $0.offset)), .int(0), .int(0), .text($0.element)] }, notices: [Self.sampleNotice], rowsRead: 0)
        }
        let lines = [
            "Sort  (cost=48.27..49.32 rows=420 width=44)", "  Sort Key: (sum(orders.total)) DESC",
            "  ->  HashAggregate  (cost=22.40..28.70 rows=420 width=44)", "        Group Key: orders.status",
            "        ->  Seq Scan on orders  (cost=0.00..19.20 rows=420 width=18)", "              Filter: (total > '0'::numeric)",
        ]
        return ResultSet(columns: [ResultColumn(name: "QUERY PLAN", typeName: "text", kind: .text)], rows: lines.map { [.text($0)] }, notices: [Self.sampleNotice])
    }
}

extension DemoDatabase {
    /// Rows of a table in the main schema.
    func rows(named name: String) -> [ResultRow] { index(schema: nil, name: name).map { tables[$0].rows } ?? [] }
}

extension ServerInfo {
    static func demo(_ engine: Engine) -> ServerInfo {
        switch engine {
        case .postgres: ServerInfo(product: "PostgreSQL", version: "17.5")
        case .mysql: ServerInfo(product: "MySQL", version: "8.4.5")
        case .sqlite: ServerInfo(product: "SQLite", version: "3.54.0")
        case .bigquery: ServerInfo(product: "BigQuery", version: "API v2")
        case .redis: ServerInfo(product: "Redis", version: "7.4.2")
        case .memcached: ServerInfo(product: "Memcached", version: "1.6.38")
        case .mongodb: ServerInfo(product: "MongoDB", version: "8.0.9")
        }
    }
}
