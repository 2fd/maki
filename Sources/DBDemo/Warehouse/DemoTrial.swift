import DBCore
import Foundation

/// What BigQuery would say about a text without running it. The tables count as the ones of a busy shop, because nobody pays for these few rows.
struct DemoTrial: Sendable {
    /// As BigQuery calls it, like `SELECT` or `SCRIPT`.
    let type: String
    let kind: StatementKind
    /// Data that it reads. `nil` when BigQuery cannot tell.
    let bytes: Int64?
    /// Each one costs something, however small it is.
    let tableCount: Int

    var isScript: Bool { type == "SCRIPT" }
    var isChangeOfRows: Bool { kind == .write }

    private static let changesOfRows: Set = ["insert", "update", "delete", "merge", "truncate"], definitions: Set = ["create", "alter", "drop"]
    private static let scripts: Set = ["begin", "declare", "set", "if", "call", "execute"]
    /// As if every row of the demo were tens of thousands.
    private static let bytesPerCell: Int64 = 24 * 40_000

    init(_ text: String, in database: DemoDatabase) throws {
        let statements = DemoStatement.split(text), dialect = database.dialect
        guard let first = statements.first else { throw dialect.syntaxError(near: "", position: 0) }
        for statement in statements where !dialect.demo.reads.union(dialect.demo.writes).contains(statement.command) {
            throw dialect.syntaxError(near: String(statement.text.prefix(max(1, statement.command.count))), position: statement.offset)
        }
        let command = first.command
        if statements.count > 1 || Self.scripts.contains(command) { (type, kind) = ("SCRIPT", .unknown) }
        else if dialect.demo.reads.contains(command) { (type, kind) = ("SELECT", .read) }
        else if Self.changesOfRows.contains(command) { (type, kind) = (command == "truncate" ? "TRUNCATE_TABLE" : command.uppercased(), .write) }
        else if Self.definitions.contains(command) { (type, kind) = ("\(command.uppercased())_TABLE", .schemaChange) }
        else { (type, kind) = (command.uppercased(), .administration) }

        let tables = try kind == .schemaChange ? [] : statements.flatMap { try Self.tables(in: $0, of: database) }
        tableCount = Set(tables.map(\.ref)).count
        // The number of rows is known without reading them.
        let isCount = text.wholeMatch(of: /(?i)\s*select\s+count\s*\(\s*\*\s*\)\s+from\s+\S+\s*/) != nil
        let sizes = isCount ? [] : Dictionary(tables.map { ($0.ref, Self.size(of: $0, in: text)) }) { first, _ in first }.values.map(\.self)
        bytes = sizes.isEmpty ? nil : sizes.reduce(0, +)
    }

    /// The ones behind a view too, because they are what is read.
    private static func tables(in statement: DemoStatement, of database: DemoDatabase) throws -> [DemoTable] {
        let text = statement.text
        let temporary = Set(text.matches(of: /(?i)\b(\w+)\s+as\s*\(/).map { $0.1.lowercased() })
        return try text.matches(of: /(?i)\b(?:from|join|into|update|merge|table)\s+([`\w][\w.`-]*)/).flatMap { match -> [DemoTable] in
            let parts = match.1.filter { $0 != "`" }.split(separator: ".").map(String.init)
            guard let name = parts.last, !["into", "select", "unnest"].contains(name.lowercased()), !(parts.count == 1 && temporary.contains(name.lowercased())) else { return [] }
            guard let index = database.index(schema: parts.dropLast().last, name: name) else {
                let position = statement.offset + text.utf16.distance(from: text.startIndex, to: match.1.startIndex)
                throw database.dialect.missingTable(parts.joined(separator: "."), position: position)
            }
            let table = database.tables[index]
            guard table.ref.kind == .view else { return [table] }
            return database.tables.filter { $0.view == nil && table.view?.definition.contains(".\($0.ref.name) ") == true }
        }
    }

    /// BigQuery reads whole columns, and only the ones that the text names.
    private static func size(of table: DemoTable, in text: String) -> Int64 {
        let names = table.columnInfos.map(\.name), words = Set(text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init))
        let used = text.contains("*") ? names.count : max(1, names.count { words.contains($0) })
        return Int64(max(1, table.rows.count) * used) * bytesPerCell
    }
}

// MARK: Cost

extension DemoTrial {
    /// Only the price of the United States is known, as in the driver.
    private static let dollarsPerTebibyte: Decimal = 6.25
    private static let smallest: Int64 = 10 << 20

    /// - Parameter limit: Bytes of the connection.
    func estimate(for place: BigQueryProject, limit: Int64) -> QueryEstimate {
        let region = place.location ?? "US", isPlain = kind == .read || isChangeOfRows
        var estimate = QueryEstimate(billingProject: place.payingProject, region: region, kind: kind, statementType: type)
        func warn(_ severity: StatementWarning.Severity, _ message: String) { estimate.warnings.append(StatementWarning(severity: severity, message: message)) }
        guard isPlain else {
            estimate.scan = bytes.map(QueryEstimate.Scan.atLeast) ?? .unknown
            // A change of the schema reads nothing.
            warn(kind == .schemaChange ? .info : .caution, "BigQuery cannot tell in advance everything that this reads and does.")
            return estimate
        }
        guard let bytes else { return estimate }
        estimate.scan = .atMost(bytes)
        let cost = QueryEstimate.Cost(amount: Decimal(max(bytes, Self.smallest * Int64(max(1, tableCount)))) * Self.dollarsPerTebibyte / Decimal(Int64(1) << 40))
        if region.uppercased() == "US" { estimate.cost = cost } else {
            warn(.info, "This app does not know the price of \(region). In the United States it would be \(Self.text(cost)).")
        }
        if bytes > limit { warn(.caution, "It can read more than the limit of this connection, which is \(ByteText.size(limit)). BigQuery refuses it then.") }
        return estimate
    }

    static func text(_ cost: QueryEstimate.Cost) -> String {
        cost.amount < 0.01 ? "less than $0.01" : "about $" + cost.amount.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
    }
}

extension QueryEstimate {
    /// `It reads 3.8 GiB at most, about $0.02 at the on-demand price, billed to “example-billing”, in US.`
    var summary: String {
        let amount = switch scan {
        case .atMost(let bytes): "It reads \(ByteText.size(bytes)) at most"
        case .atLeast(let bytes): "It reads \(ByteText.size(bytes)) or more"
        case .unknown: "BigQuery does not say how much it reads"
        }
        let price = cost.map { "\(DemoTrial.text($0)) at the on-demand price" } ?? "cost unknown"
        return "\(amount), \(price)" + (billingProject.map { ", billed to “\($0)”" } ?? "") + (region.map { ", in \($0)" } ?? "") + "."
    }
}
