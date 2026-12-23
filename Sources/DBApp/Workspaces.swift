import DBCore
import DBWorkspaceUI
import Observation

/// The workspaces that are open, one for each connection (WIN-1). They outlive a redraw of their window, and the lock (LOCK-7).
@MainActor @Observable
final class Workspaces {
    private(set) var all: [ConnectionConfig.ID: WorkspaceModel] = [:]
    @ObservationIgnored private let services: WorkspaceServices

    init(services: WorkspaceServices) { self.services = services }

    func open(_ connection: ConnectionConfig) {
        if all[connection.id] == nil { all[connection.id] = WorkspaceModel(connection: connection, services: services) }
    }

    /// The user edited connections: the ones that are open follow.
    func update(with connections: [ConnectionConfig]) {
        for connection in connections { all[connection.id]?.update(connection) }
    }

    func close(_ id: ConnectionConfig.ID) { all.removeValue(forKey: id)?.close() }

    /// Returns the ones that it closed.
    func closeAll() -> [WorkspaceModel] {
        let closed = Array(all.values)
        for id in Array(all.keys) { close(id) }
        return closed
    }

    var unsavedChangeCount: Int { all.values.reduce(0) { $0 + $1.unsavedChangeCount } }
    /// Without the dumps and restores.
    var runningQueryCount: Int { all.values.reduce(0) { $0 + $1.runningQueryCount - $1.runningTransferCount } }
    var runningDumpCount: Int { all.values.reduce(0) { $0 + $1.runningTransferCount } - restoringServices.count }
    /// One for each restore.
    var restoringServices: [ServiceKind] { all.values.compactMap(\.restoringService) }
}
