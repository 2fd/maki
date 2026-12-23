import Foundation

public struct ResultColumn: Sendable, Hashable {
    public var name: String
    /// Server type name, e.g. `int8`, `varchar(255)`, `objectId`.
    public var typeName: String
    public var kind: ValueKind

    public init(name: String, typeName: String = "", kind: ValueKind = .other) {
        self.name = name
        self.typeName = typeName
        self.kind = kind
    }
}

public typealias ResultRow = [DBValue]

/// The outcome of one statement. Statements that return no rows have empty `columns`.
public struct ResultSet: Sendable, Hashable {
    public var columns: [ResultColumn]
    public var rows: [ResultRow]
    /// Rows changed by a write; `nil` when the server does not report it.
    public var affectedRows: Int?
    /// Server summary, e.g. `SELECT 3`, `OK`.
    public var commandTag: String?
    public var duration: Duration
    /// True when the row limit cut the result (ENG-5).
    public var isTruncated: Bool
    /// Server notices and warnings.
    public var notices: [String]
    /// For documents (MongoDB): the full document of each row as relaxed Extended JSON, parallel to `rows`.
    public var documents: [String]?

    public init(columns: [ResultColumn] = [], rows: [ResultRow] = [], affectedRows: Int? = nil, commandTag: String? = nil,
                duration: Duration = .zero, isTruncated: Bool = false, notices: [String] = [], documents: [String]? = nil) {
        self.columns = columns
        self.rows = rows
        self.affectedRows = affectedRows
        self.commandTag = commandTag
        self.duration = duration
        self.isTruncated = isTruncated
        self.notices = notices
        self.documents = documents
    }
}
