import DBCore
import Foundation

/// What to ask before quitting, if there is something to lose.
struct QuitQuestion: Equatable {
    var changes = 0
    var queries = 0
    /// Statements of agents that the user approved.
    var requests = 0
    /// Of the user and of the agents, like the restores.
    var dumps = 0
    /// The service of each restore.
    var restores: [ServiceKind] = []

    /// `nil` when nothing would be lost.
    init?(changes: Int = 0, queries: Int = 0, requests: Int = 0, dumps: Int = 0, restores: [ServiceKind] = []) {
        guard changes > 0 || queries > 0 || requests > 0 || dumps > 0 || !restores.isEmpty else { return nil }
        (self.changes, self.queries, self.requests, self.dumps, self.restores) = (changes, queries, requests, dumps, restores)
    }

    @MainActor
    init?(_ services: AppServices) {
        let settings = services.settings, workspaces = services.workspaces
        let changes = settings.confirmsDiscardingChanges ? workspaces.unsavedChangeCount : 0
        guard settings.confirmsStoppingQueries else {
            self.init(changes: changes)
            return
        }
        let approved = services.approvedRequests.running
        self.init(changes: changes, queries: workspaces.runningQueryCount, requests: approved.count { $0 == .statement },
                  dumps: workspaces.runningDumpCount + approved.count { $0 == .dump },
                  restores: workspaces.restoringServices + approved.compactMap { if case .restore(let service) = $0 { service } else { nil } })
    }

    var title: String {
        switch changes {
        case 0: "Quit \(AppIdentity.appName)?"
        case 1: "Quit and discard 1 change?"
        default: "Quit and discard \(changes.formatted()) changes?"
        }
    }

    var message: String {
        [
            changes > 0 ? "The changes in the open tabs are not saved." : nil,
            Self.stopping(queries, "A query", "queries"),
            Self.stopping(requests, "A statement that you approved for an agent", "statements that you approved for agents"),
            Self.stopping(dumps, "A dump", "dumps").map { "\($0) \(dumps == 1 ? "Its file" : "Their files") will be deleted." },
            Self.stopping(restores.count, "A restore", "restores").map { ([$0] + remains).joined(separator: " ") },
        ].compactMap(\.self).joined(separator: "\n")
    }

    private static func stopping(_ count: Int, _ one: String, _ many: String) -> String? {
        switch count {
        case ...0: nil
        case 1: "\(one) is still running and will be stopped."
        default: "\(count.formatted()) \(many) are still running and will be stopped."
        }
    }

    private static func list(_ names: [String]) -> String { names.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) }

    /// What the restores leave in the databases (DMP-9).
    private var remains: [String] {
        RestoreUndo.allCases.compactMap { undo in
            let services = ServiceKind.allCases.filter { $0.restoreUndo == undo && restores.contains($0) }.map(\.displayName)
            guard !services.isEmpty else { return nil }
            let names = Self.list(services)
            return switch undo {
            case .whole: "\(names) undoes what it restored."
            case .unlessWarned: "\(names) undoes what it restored, unless the file has statements that do not work inside a transaction."
            case .onlyFailures: "\(names) goes on by itself with a file that it already has."
            case .inParts: "\(names) keeps the parts that it already saved."
            case .nothing: "\(names) cannot undo what was already restored."
            }
        }
    }

    @MainActor var notice: Notice { Notice(title: title, message: message, confirmation: changes > 0 ? "Discard changes" : "Quit") }
}
