import DBConnectionsUI
import DBWorkspaceUI
import SwiftUI

/// The menu bar (WIN-8). While the app is locked only Unlock and Quit work, and no item has the name of anything (LOCK-3).
struct AppCommands: Commands {
    let services: AppServices
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @FocusedValue(\.connections) private var connections
    @FocusedValue(\.workspace) private var workspace

    var body: some Commands {
        let _ = services.windows.connect(openWindow, openSettings)
        CommandGroup(replacing: .appInfo) { AboutItem(services: services); UpdateItem(services: services) }
        CommandGroup(replacing: .appSettings) { AppItems(services: services) }
        CommandGroup(replacing: .newItem) { NewItems(services: services) }
        SidebarCommands()
        TextEditingCommands()
        WorkspaceMenus(isDisabled: services.lock.isContentHidden)
        CommandMenu("Connection") { ConnectionItems(services: services, selection: connections?.selection ?? workspace?.id, isListInFront: connections != nil) }
        CommandGroup(before: .windowList) { WindowItems(services: services) }
        // There is no help book. The menu still finds commands by name.
        CommandGroup(replacing: .help) {}
    }
}

extension FocusedValues {
    /// The model of the connections window, while it is in front.
    @Entry var connections: ConnectionsModel?
}
