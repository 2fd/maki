import Foundation

public struct ServerInfo: Sendable, Hashable {
    /// Detected product, e.g. `PostgreSQL`, `CockroachDB`, `MariaDB`, `Valkey`.
    public var product: String
    public var version: String
    public init(product: String, version: String) { self.product = product; self.version = version }
}

public enum ObjectKind: String, Sendable, Hashable, Codable {
    case table, view, materializedView, foreignTable, collection
    public var isEditable: Bool { self == .table || self == .collection }
}

/// A table, view or collection.
public struct ObjectRef: Sendable, Hashable, Identifiable, Codable {
    /// Postgres schema, or BigQuery dataset. `nil` for MySQL, SQLite and MongoDB, where the session database applies.
    public var schema: String?
    public var name: String
    public var kind: ObjectKind
    public init(schema: String? = nil, name: String, kind: ObjectKind = .table) {
        self.schema = schema
        self.name = name
        self.kind = kind
    }
    public var id: String { "\(kind.rawValue):\(schema ?? "").\(name)" }
    public var qualifiedName: String { schema.map { "\($0).\(name)" } ?? name }
}

public struct ObjectInfo: Sendable, Hashable, Identifiable, Codable {
    public var ref: ObjectRef
    /// Planner or metadata estimate; never an exact count.
    public var estimatedRows: Int?
    public var sizeBytes: Int?
    public var comment: String?
    public init(ref: ObjectRef, estimatedRows: Int? = nil, sizeBytes: Int? = nil, comment: String? = nil) {
        self.ref = ref
        self.estimatedRows = estimatedRows
        self.sizeBytes = sizeBytes
        self.comment = comment
    }
    public var id: String { ref.id }
}

public struct ColumnInfo: Sendable, Hashable, Identifiable {
    public var name: String
    public var typeName: String
    public var kind: ValueKind
    public var isNullable: Bool
    public var defaultValue: String?
    public var isPrimaryKey: Bool
    /// Identity, serial, auto-increment or generated: may be left out of an INSERT.
    public var isGenerated: Bool
    public var enumValues: [String]
    public var comment: String?
    public init(name: String, typeName: String, kind: ValueKind, isNullable: Bool = true, defaultValue: String? = nil,
                isPrimaryKey: Bool = false, isGenerated: Bool = false, enumValues: [String] = [], comment: String? = nil) {
        self.name = name
        self.typeName = typeName
        self.kind = kind
        self.isNullable = isNullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.isGenerated = isGenerated
        self.enumValues = enumValues
        self.comment = comment
    }
    public var id: String { name }
}

public struct IndexInfo: Sendable, Hashable, Identifiable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    public var isPrimary: Bool
    /// `btree`, `gin`, `hash`, …
    public var method: String?
    /// Partial index predicate, if any.
    public var predicate: String?
    public init(name: String, columns: [String], isUnique: Bool = false, isPrimary: Bool = false, method: String? = nil, predicate: String? = nil) {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
        self.isPrimary = isPrimary
        self.method = method
        self.predicate = predicate
    }
    public var id: String { name }
}

public struct ForeignKeyInfo: Sendable, Hashable, Identifiable {
    public var name: String
    public var columns: [String]
    public var target: ObjectRef
    public var targetColumns: [String]
    public var onUpdate: String?
    public var onDelete: String?
    public init(name: String, columns: [String], target: ObjectRef, targetColumns: [String], onUpdate: String? = nil, onDelete: String? = nil) {
        self.name = name
        self.columns = columns
        self.target = target
        self.targetColumns = targetColumns
        self.onUpdate = onUpdate
        self.onDelete = onDelete
    }
    public var id: String { name }
}

public struct ObjectStructure: Sendable, Hashable {
    public var ref: ObjectRef
    public var columns: [ColumnInfo]
    public var indexes: [IndexInfo]
    public var foreignKeys: [ForeignKeyInfo]
    public var ddl: String?
    /// `nil` when nobody knows. Only interactive sessions ask.
    public var privileges: TablePrivileges?
    public init(ref: ObjectRef, columns: [ColumnInfo], indexes: [IndexInfo] = [], foreignKeys: [ForeignKeyInfo] = [], ddl: String? = nil,
                privileges: TablePrivileges? = nil) {
        self.ref = ref
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.ddl = ddl
        self.privileges = privileges
    }

    /// Columns that identify one row: the primary key, else a full unique index over non-null columns.
    /// Empty means rows cannot be edited (DAT-5).
    public var identityColumns: [String] {
        let primary = columns.filter(\.isPrimaryKey).map(\.name)
        if !primary.isEmpty { return primary }
        let nullable = Set(columns.filter(\.isNullable).map(\.name))
        let known = Set(columns.map(\.name))
        return indexes
            .filter { $0.isUnique && $0.predicate == nil && !$0.columns.isEmpty
                && $0.columns.allSatisfy { known.contains($0) && !nullable.contains($0) } }
            .map(\.columns)
            .min { ($0.count, $0.joined()) < ($1.count, $1.joined()) } ?? []
    }
}
