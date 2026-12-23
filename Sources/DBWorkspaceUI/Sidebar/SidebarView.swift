import DBCore
import DBDesign
import SwiftUI

/// The three lists of the sidebar (WIN-3).
struct SidebarView: View {
    @Environment(WorkspaceModel.self) private var workspace

    var body: some View {
        @Bindable var workspace = workspace
        VStack(spacing: Spacing.small) {
            SegmentedNavigator("Sidebar", selection: $workspace.sidebarSection, items: WorkspaceModel.SidebarSection.allCases.map { ($0, title(of: $0)) })
                .padding(.horizontal, Spacing.medium)
            switch workspace.sidebarSection {
            case .objects: if workspace.connection.engine.isKeyValue { KeyNavigator() } else { ObjectNavigator() }
            case .queries: QueryNavigator()
            case .history: HistoryNavigator()
            }
        }
        .padding(.top, Spacing.small)
    }

    private func title(of section: WorkspaceModel.SidebarSection) -> String {
        switch section {
        case .objects: workspace.connection.engine.isSQL ? "Objects" : workspace.connection.engine.objectNoun.plural
        case .queries: "Queries"
        case .history: "History"
        }
    }
}
