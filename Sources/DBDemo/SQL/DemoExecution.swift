import DBCore
import Foundation

/// Answers SQL text. It understands a few statements; the rest get a sample result with a notice that says so.
struct DemoExecution {
    let database: DemoDatabase
    let isReadOnly: Bool

    private static let readCommands: Set = ["select", "with", "values", "table", "show", "describe", "desc", "explain"]
    private static let writeCommands: Set = [
        "insert", "update", "delete", "merge", "replace", "create", "alter", "drop", "truncate", "grant", "revoke", "begin", "start", "commit",
        "rollback", "set", "use", "call", "do", "copy", "vacuum", "analyze", "refresh", "comment",
    ]

    func run(_ text: String) throws -> [ResultSet] {
        let statements = DemoStatement.split(text)
        guard !isReadOnly || statements.count <= 1 else { throw DBError.unsupported("A read-only session runs one statement at a time.") }
        return try statements.map(run)
    }

    private func run(_ statement: DemoStatement) throws -> ResultSet {
        let command = statement.command
        if Self.readCommands.contains(command) {
            var result = try command == "explain" ? plan : read(statement)
            if database.dialect == .postgres { result.commandTag = command == "explain" ? "EXPLAIN" : "SELECT \(result.rows.count)" }
            return result
        }
        guard Self.writeCommands.contains(command) else {
            let word = command.isEmpty ? String(statement.text.prefix(1)) : String(statement.text.prefix(command.count))
            throw database.dialect.syntaxError(near: word, position: statement.offset)
        }
        guard !isReadOnly else { throw database.dialect.readOnly(command) }
        let changesRows = ["insert", "update", "delete", "merge", "replace"].contains(command)
        return ResultSet(affectedRows: changesRows ? 1 : nil, commandTag: command.uppercased() + (command == "insert" ? " 0 1" : changesRows ? " 1" : ""),
                         notices: ["Demo data: the statement was accepted but nothing changed."])
    }

    // MARK: Reads

    private func read(_ statement: DemoStatement) throws -> ResultSet {
        let text = statement.text
        if text.wholeMatch(of: /(?i)select\s+version\s*\(\s*\)/) != nil {
            let info = ServerInfo.demo(database.dialect == .postgres ? .postgres : .mysql)
            return ResultSet(columns: [ResultColumn(name: "version", typeName: "text", kind: .text)], rows: [[.text("\(info.product) \(info.version)")]])
        }
        guard let source = text.firstMatch(of: /(?i)\bfrom\s+(["`\w][\w."`]*)/) else {
            return ResultSet(columns: [ResultColumn(name: "sample", typeName: "int4", kind: .integer)], rows: [[.int(1)]], notices: [Self.sampleNotice])
        }
        let table = try table(named: source.1, in: statement)
        let rows = database.rows(of: table)

        if text.wholeMatch(of: /(?i)select\s+count\s*\(\s*\*\s*\)\s+from\s+\S+/) != nil {
            return ResultSet(columns: [ResultColumn(name: "count", typeName: "int8", kind: .integer)], rows: [[.int(Int64(rows.count))]])
        }
        if table.ref.name == "orders", text.firstMatch(of: /(?i)\bgroup\s+by\s+status\b/) != nil { return ordersByStatus(rows, statusColumn: table.resultColumns[3]) }
        if let match = text.wholeMatch(of: /(?i)select\s+\*\s+from\s+\S+(?:\s+limit\s+(\d+))?/) {
            return ResultSet(columns: table.resultColumns, rows: Array(rows.prefix(match.1.flatMap { Int($0) } ?? .max)))
        }
        return ResultSet(columns: table.resultColumns, rows: Array(rows.prefix(50)), notices: [Self.sampleNotice])
    }

    private static let sampleNotice = "Demo data: this is a sample result. The query was not evaluated."

    private func table(named name: Substring, in statement: DemoStatement) throws -> DemoTable {
        let parts = name.split(separator: ".").map { $0.filter { $0 != "\"" && $0 != "`" } }
        guard let last = parts.last, let index = database.index(schema: parts.count > 1 ? parts[0] : nil, name: last) else {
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
            return (revenue, [.text(status), .int(Int64(group.count)), DemoShop.money(revenue)])
        }
        return ResultSet(columns: [statusColumn,
                                   ResultColumn(name: "orders", typeName: "int8", kind: .integer),
                                   ResultColumn(name: "revenue", typeName: "numeric", kind: .decimal)],
                         rows: rows.sorted { $0.revenue > $1.revenue }.map(\.row))
    }

    private var plan: ResultSet {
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
        case .redis: ServerInfo(product: "Redis", version: "7.4.2")
        case .memcached: ServerInfo(product: "Memcached", version: "1.6.38")
        case .mongodb: ServerInfo(product: "MongoDB", version: "8.0.9")
        }
    }
}
