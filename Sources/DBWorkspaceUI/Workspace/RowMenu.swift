import DBCore
import DBDesign
import SwiftUI

extension WorkspaceModel {
    /// The context menu of some rows: the ways to copy them, and what else can be done now.
    func rowMenu(_ commands: [WorkspaceCommand]) -> [GridMenuItem] {
        let formats = CopyFormat.options(for: connection.engine)
        let available = commands.filter(canPerform)
        return [GridMenuItem("Copy as", symbol: WorkspaceCommand.copy(.tsv).symbol, children: formats.map { menuItem(.copy($0), title: $0.title) })]
            + (available.isEmpty ? [] : [.separator]) + available.map { menuItem($0) }
    }

    private func menuItem(_ command: WorkspaceCommand, title: String? = nil) -> GridMenuItem {
        GridMenuItem(title ?? self.title(of: command), symbol: command.symbol) { [weak self] in self?.perform(command) }
    }
}

/// The same menu for a list of SwiftUI.
struct RowMenuItems: View {
    @Environment(WorkspaceModel.self) private var workspace
    let commands: [WorkspaceCommand]

    var body: some View {
        Menu("Copy as") {
            ForEach(CopyFormat.options(for: workspace.connection.engine), id: \.self) { CommandMenuButton(.copy($0), title: $0.title, workspace: workspace) }
        }
        let available = commands.filter(workspace.canPerform)
        if !available.isEmpty { Divider() }
        ForEach(available, id: \.self) { CommandMenuButton($0, workspace: workspace) }
    }
}
