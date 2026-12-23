import DBCore

/// Why the rows of a table cannot be edited (DAT-5, QRY-5).
enum EditBlocker: Equatable {
    case safeMode
    case kind(ObjectKind)
    case noIdentity
    case structureUnavailable(String)

    /// Short, for a label.
    var title: String {
        switch self {
        case .safeMode: "Read-only connection"
        case .kind(let kind): "Read-only \(kind.noun)"
        case .noIdentity: "Read-only: no unique key"
        case .structureUnavailable: "Read-only: structure not loaded"
        }
    }

    var explanation: String {
        switch self {
        case .safeMode: "The safe mode of this connection is Read-only. Change it in the connection settings to edit."
        case .kind(let kind): "The rows of a \(kind.noun) cannot be edited. Edit what it reads from."
        case .noIdentity: "Without a primary key, or a unique index over columns that are never NULL, an edit could change other rows too."
        case .structureUnavailable(let message): "The columns of the table could not be read: \(message)"
        }
    }
}

extension ObjectKind {
    var noun: String {
        switch self {
        case .table: "table"
        case .view: "view"
        case .materializedView: "materialized view"
        case .foreignTable: "foreign table"
        case .collection: "collection"
        }
    }

    var plural: String {
        switch self {
        case .table: "Tables"
        case .view: "Views"
        case .materializedView: "Materialized views"
        case .foreignTable: "Foreign tables"
        case .collection: "Collections"
        }
    }

    var symbol: String {
        switch self {
        case .table: "tablecells"
        case .view: "eye"
        case .materializedView: "square.stack.3d.up"
        case .foreignTable: "network"
        case .collection: "tray.full"
        }
    }
}
