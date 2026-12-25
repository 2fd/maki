import DBCore

/// Why the rows of a table cannot be edited (DAT-5, QRY-5).
enum EditBlocker: Equatable {
    case safeMode
    /// This app does not edit what the service has (BQ-6).
    case service(ServiceKind)
    /// The connection asks for it, as in `mode=ro` (LITE-1).
    case readOnlyFile(isImmutable: Bool)
    case kind(ObjectKind)
    /// The server does not let the user change the rows (WIN-10).
    case permissions
    case noIdentity
    case structureUnavailable(String)

    /// Short, for a label.
    var title: String {
        switch self {
        case .safeMode: "Read-only connection"
        case .service(let kind): "Read-only: \(kind.displayName)"
        case .readOnlyFile: "Read-only file"
        case .kind(let kind): "Read-only \(kind.noun)"
        case .permissions: "Read-only for this user"
        case .noIdentity: "Read-only: no unique key"
        case .structureUnavailable: "Read-only: structure not loaded"
        }
    }

    var explanation: String {
        switch self {
        case .safeMode: "The safe mode of this connection is Read-only. Change it in the connection settings to edit."
        case .service(let kind): "The tables of \(kind.displayName) cannot be edited here yet. To change rows, write a statement such as UPDATE in a query."
        case .readOnlyFile(let isImmutable): "The connection opens the file \(isImmutable ? "as one that nothing changes" : "only to read"). Change it in the connection settings to edit."
        case .kind(let kind): "The rows of a \(kind.noun) cannot be edited. Edit what it reads from."
        case .permissions: "The server does not let this user add, change or delete rows here. If that changed, refresh the table, or reconnect."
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
