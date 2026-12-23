import DBCore
import Foundation
import Observation

/// What every kind of tab does. A new kind is a model that conforms to this, a case in `WorkspaceTab.Content` and a view for it
/// in `TabContentView`.
@MainActor
protocol TabModel: AnyObject, Observable {
    var title: String { get }
    /// Full name and kind, for the tooltip and VoiceOver.
    var detail: String { get }
    var symbol: String { get }
    var unsavedChangeCount: Int { get }
    /// Its sheet has to be answered before anything else.
    var isShowingSheet: Bool { get }
    /// What closing the tab would break off, besides changes.
    var interruption: TabInterruption? { get }
    /// Its content belongs to the current database, so changing it closes the tab.
    var belongsToDatabase: Bool { get }

    /// The tab came to the front. The first time, it loads its content.
    func activate()
    /// Shows the changes to the user and saves them; `completion` only runs if they were saved.
    func saveChanges(then completion: @escaping @MainActor () -> Void)
    func discardChanges()
    /// The user edited the connection, perhaps its safe mode. Work that would be lost with the session is not lost here: the window asks.
    func connectionChanged()
    /// The tab is gone: stop everything.
    func close()
    /// Takes in what is being typed. False when it is not valid, and then the user stays there.
    func finishEditing() -> Bool

    /// What the command does in this tab, if its usual name does not say it well.
    func title(of command: WorkspaceCommand) -> String?
    func canPerform(_ command: WorkspaceCommand) -> Bool
    /// Only called when `canPerform` is true.
    func perform(_ command: WorkspaceCommand)
}

extension TabModel {
    func title(of command: WorkspaceCommand) -> String? { nil }
}

enum TabInterruption { case query, transaction }

@MainActor @Observable
final class WorkspaceTab: Identifiable {
    enum Content {
        case table(TableTabModel)
        case query(QueryTabModel)
        case key(KeyTabModel)
        case statistics(StatisticsTabModel)
    }

    nonisolated let id = UUID()
    let content: Content
    /// The next object opened with one click takes its place (WIN-4).
    fileprivate(set) var isPreview: Bool

    init(_ content: Content, isPreview: Bool = false) {
        self.content = content
        self.isPreview = isPreview
    }

    var model: any TabModel {
        switch content {
        case .table(let model): model
        case .query(let model): model
        case .key(let model): model
        case .statistics(let model): model
        }
    }

    var query: QueryTabModel? { if case .query(let query) = content { query } else { nil } }
    var key: KeyTabModel? { if case .key(let key) = content { key } else { nil } }
    /// Refreshing it says nothing about the list of keys.
    var isAboutKeys: Bool {
        switch content {
        case .key, .statistics: true
        case .table, .query: false
        }
    }

    func pin() { isPreview = false }
}
