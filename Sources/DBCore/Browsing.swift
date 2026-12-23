import Foundation

public enum FilterOperator: String, CaseIterable, Sendable, Hashable, Codable {
    case equals, notEquals, lessThan, lessOrEqual, greaterThan, greaterOrEqual
    case contains, notContains, startsWith, endsWith
    /// Comma separated list.
    case inList
    case isNull, isNotNull
    public var needsValue: Bool { self != .isNull && self != .isNotNull }
}

public struct FilterCondition: Sendable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var column: String
    public var op: FilterOperator
    public var value: String
    public var isEnabled: Bool
    public init(id: UUID = UUID(), column: String, op: FilterOperator = .equals, value: String = "", isEnabled: Bool = true) {
        self.id = id
        self.column = column
        self.op = op
        self.value = value
        self.isEnabled = isEnabled
    }
}

public enum RowFilter: Sendable, Hashable, Codable {
    case none
    case conditions([FilterCondition], matchAll: Bool)
    /// A raw `WHERE` body for SQL, or a find filter for MongoDB.
    case raw(String)
}

public struct SortOrder: Sendable, Hashable, Codable {
    public var column: String
    public var ascending: Bool
    public init(column: String, ascending: Bool = true) { self.column = column; self.ascending = ascending }
}

public struct BrowseRequest: Sendable, Hashable {
    public var object: ObjectRef
    public var filter: RowFilter
    public var sort: [SortOrder]
    public var offset: Int
    public var limit: Int
    public init(object: ObjectRef, filter: RowFilter = .none, sort: [SortOrder] = [], offset: Int = 0, limit: Int = 300) {
        self.object = object
        self.filter = filter
        self.sort = sort
        self.offset = offset
        self.limit = limit
    }
}

public struct RowCount: Sendable, Hashable {
    public var value: Int
    public var isEstimate: Bool
    public init(value: Int, isEstimate: Bool) { self.value = value; self.isEstimate = isEstimate }
}

// MARK: Editing

/// One staged change (DAT-4). `identity` maps identity columns to their original values.
/// For MongoDB, identity is `_id` as Extended JSON and `document` replaces the whole document (DOC-3).
public enum RowChange: Sendable, Hashable {
    case insert(values: [String: DBValue])
    case update(identity: [String: DBValue], values: [String: DBValue])
    case delete(identity: [String: DBValue])
    case insertDocument(json: String)
    case replaceDocument(identity: [String: DBValue], json: String)
}

public struct ChangeSet: Sendable, Hashable {
    public var object: ObjectRef
    /// Needed to quote and cast literals.
    public var columns: [ColumnInfo]
    public var changes: [RowChange]
    public init(object: ObjectRef, columns: [ColumnInfo], changes: [RowChange]) {
        self.object = object
        self.columns = columns
        self.changes = changes
    }
}
