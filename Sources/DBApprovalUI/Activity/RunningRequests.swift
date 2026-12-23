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
        kind == .restore ? service?.stopWarning ?? "What it already did may stay in the database." : nil
    }
}

/// What a restore leaves in the database, for people (DMP-9).
extension ServiceKind {
    /// Before the user stops it.
    fileprivate var stopWarning: String {
        switch restoreUndo {
        case .whole: "\(displayName) undoes it, so nothing of the restore stays in the database."
        case .unlessWarned: "\(displayName) undoes it, unless the file has statements that don’t work inside a transaction. In that case, what it already did stays in the database."
        case .onlyFailures: "If \(displayName) already has the file, it goes on with the restore, and \(AppIdentity.appName) only stops following it."
        case .inParts: "\(displayName) may have saved a part of it already. That part stays in the database."
        case .nothing: "\(displayName) can’t undo a restore, so what it already did stays in the database."
        }
    }

    /// After the user stopped it.
    var stoppedRestore: String {
        switch restoreUndo {
        case .whole: "\(displayName) undid it."
        case .unlessWarned: "\(displayName) undid it, unless the file has statements that don’t work inside a transaction."
        case .onlyFailures: "If \(displayName) already had the file, it went on with the restore, so all of it may be in the database."
        case .inParts, .nothing: failedRestore ?? ""
        }
    }

    /// After it failed. `nil` when nothing of it stays.
    var failedRestore: String? {
        switch restoreUndo {
        case .whole, .onlyFailures, .unlessWarned: nil
        case .inParts: "\(displayName) can save a restore in parts, so part of it may be in the database."
        case .nothing: "\(displayName) can’t undo a restore, so part of it may be in the database."
        }
    }
}
