import DBCore
import Foundation

extension RestoreUndo {
    /// Of this file.
    init(_ connection: ConnectionConfig, _ inspection: DumpInspection) {
        let usual = connection.serviceKind.restoreUndo
        self = usual == .unlessWarned && inspection.warnings.isEmpty ? .whole : usual
    }

    // MARK: For people

    /// Before it starts.
    func promise(_ service: String) -> String {
        switch self {
        case .whole: "It runs in one transaction. If it fails, \(service) undoes it."
        case .unlessWarned: "If it fails, \(service) undoes it, unless a warning says that a part will stay."
        case .onlyFailures: "If it fails, \(service) undoes it. Once \(service) has the file, it goes on even if you stop the restore here."
        case .inParts: "It runs in one transaction if \(service) keeps it open for long enough. If not, it is saved in parts, and after a failure the first ones stay."
        case .nothing: "\(service) cannot undo a restore. If it fails halfway, what it did stays."
        }
    }

    /// Before the user stops it.
    func stopWarning(_ service: String) -> String {
        switch self {
        case .whole: "\(service) undoes it."
        case .unlessWarned: "\(service) undoes it, unless the file has statements that do not work inside a transaction. In that case, what it already did stays in the database."
        case .onlyFailures: "If \(service) already has the file, it goes on with the restore, and the app only stops following it."
        case .inParts: "\(service) may have saved a part of it already. That part stays in the database."
        case .nothing: "\(service) cannot undo a restore, so what it already did stays in the database."
        }
    }

    /// Before the window closes and stops it.
    func closingNote(_ service: String) -> String {
        switch self {
        case .whole: "\(service) undoes what it did."
        case .unlessWarned: "What it already did may stay in the database."
        case .onlyFailures: "If \(service) already has the file, it goes on with it."
        case .inParts: "The parts that it already saved stay in the database."
        case .nothing: "\(service) cannot undo what it already did."
        }
    }
}

extension Transfer {
    var service: String { connection.serviceKind.displayName }
    var undo: RestoreUndo? { if case .restore(let inspection, _) = kind { RestoreUndo(connection, inspection) } else { nil } }
    /// A restore that does not end can leave a part of it in the database, or all of it.
    var mayLeaveChanges: Bool { undo.map { $0 != .whole } ?? false }
    /// Before the user stops a restore that may leave something.
    var stopWarning: String { undo?.stopWarning(service) ?? "" }

    /// What a restore that did not end well left in the database.
    var aftermath: String? {
        guard let undo else { return nil }
        switch phase {
        case .running, .stopping, .finished: return nil
        case .failed(let failure) where failure.isOutcomeUnknown: return "Look at what \(place) has before you restore it again."
        case .stopped, .failed: break
        }
        switch undo {
        case .whole: return "\(service) undid the whole restore, so \(place) is as it was."
        case .unlessWarned: return "\(service) undid the restore, unless the file has statements that do not work inside a transaction. In that case, what it did before is still in \(place)."
        case .onlyFailures:
            if case .failed = phase { return "\(service) undoes a restore that fails, so \(place) is as it was." }
            return hasStarted ? "If \(service) already had the file, it goes on with it. Look at what \(place) has before you restore it again." : "\(service) had not started with the file, so \(place) is as it was."
        case .inParts, .nothing: break
        }
        guard hasStarted || report != nil else { return "It ended before it said that anything had changed in \(place)." }
        if undo == .inParts {
            return "\(service) can save a restore in parts, so a part of the file may be in \(place)." + (report == nil && phase != .stopped(nil) ? " The message says how far it got." : "")
        }
        // It may have been checking the file yet. The error says it, if the server knows more.
        let start = "\(service) cannot undo a restore, so anything it changed before is still in \(place)."
        return report == nil ? [start, distance.map { "It had gone through \($0)." }].compactMap(\.self).joined(separator: " ") : start
    }
}
