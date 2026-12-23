import DBCore
import DBDesign
import Foundation

/// Ways to copy rows (DAT-6).
public enum CopyFormat: Sendable, Hashable, CaseIterable {
    case tsv, csv, json, insert, markdown

    public var title: String {
        switch self {
        case .tsv: "TSV"
        case .csv: "CSV"
        case .json: "JSON"
        case .insert: "INSERT"
        case .markdown: "Markdown"
        }
    }

    /// `INSERT` only exists for SQL.
    func exportFormat(engine: Engine, object: ObjectRef) -> ExportFormat? {
        switch self {
        case .tsv: .tsv
        case .csv: .csv
        case .json: .json
        case .insert: SQLDialect(engine: engine).map { .insert($0, table: object) }
        case .markdown: .markdown
        }
    }

    static func options(for engine: Engine) -> [CopyFormat] { engine.isSQL ? allCases : allCases.filter { $0 != .insert } }
}

extension ResultSet {
    /// The result with its columns in the order of the grid. A copy looks like what the user sees.
    func arranged(like layout: GridLayout) -> ResultSet {
        let order = layout.order.filter(columns.indices.contains)
        guard order.count == columns.count else { return self }
        var result = self
        result.columns = order.map { columns[$0] }
        result.rows = rows.map { row in order.map { $0 < row.count ? row[$0] : .null } }
        return result
    }
}

extension WorkspaceContext {
    /// Puts some rows on the clipboard as the grid shows them (DAT-6).
    /// - Parameter table: for an `INSERT`, which needs a name.
    func copy(_ rows: ResultSet, as format: CopyFormat, layout: GridLayout, table: ObjectRef) throws {
        guard let format = format.exportFormat(engine: connection.engine, object: table) else { return }
        if case .insert = format { try rows.checkIsExact() }
        services.clipboard.copy(try ResultExporter.string(from: rows.arranged(like: layout), format: format))
    }
}
