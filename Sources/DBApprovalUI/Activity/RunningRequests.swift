import DBCore
import Foundation

/// The dumps and restores that the user approved for agents and that have not ended. The app knows them, and can stop each one (DMP-11).
@MainActor
public protocol RunningRequests: AnyObject {
    /// Observable. `nil` for a request that ended, or that cannot be stopped from here.
    func stopState(of request: UUID) -> StopState?
    /// The server has to stop too, so it can take a while.
    func stop(_ request: UUID)
}

public enum StopState: Sendable, Hashable { case available, stopping }

extension ActivityItem {
    /// What stays in the database, before the user stops a restore. `nil` for a dump, which loses nothing.
    var stopWarning: String? {
        guard kind == .restore else { return nil }
        guard let engine = entry.engine, engine != .postgres else {
            return "PostgreSQL undoes it, unless the file has statements that don’t work inside a transaction. In that case, what it already did stays in the database."
        }
        return "\(engine.displayName) can’t undo a restore, so what it already did stays in the database."
    }
}
