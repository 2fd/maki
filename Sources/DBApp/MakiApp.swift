import DBApprovalUI
import DBConnectionsUI
import DBCore
import DBDesign
import DBWorkspaceUI
import SwiftUI

/// The windows and the menus. Nothing opens by itself: `AppDelegate` decides when, because the app may start locked or behind the
/// others.
struct MakiApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    private var services: AppServices { delegate.services }

    var body: some Scene {
        // First, because an app whose first scene is a single window quits when that window closes.
        WindowGroup(id: Windows.workspaceScene, for: ConnectionConfig.ID.self) { $id in
            WorkspaceWindow(id: id, services: services)
        }
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .hasOnlyIcons()
        .opensOnRequest()
        .commands { AppCommands(services: services) }

        Window("Connections", id: Windows.connectionsScene) {
            VStack(spacing: 0) {
                ConnectionsView(services.connections)
                if let updater = services.updater { UpdateBanner(updater: updater) }
            }
                .focusedSceneValue(\.connections, services.connections)
                .window(.connections, in: services.windows)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 860, height: 560)
        .defaultPosition(.center)
        .windowResizability(.contentMinSize)
        .opensOnRequest()
        // `AppCommands` has an item for it, which can be turned off.
        .commandsRemoved()

        Window("CLI activity", id: Windows.activityScene) {
            AgentActivityView(services.activity).window(.activity, in: services.windows)
        }
        .defaultSize(width: 980, height: 560)
        .windowResizability(.contentMinSize)
        .hasOnlyIcons()
        .opensOnRequest()
        .commandsRemoved()

        Window("Software Update", id: Windows.updatesScene) {
            if let updater = services.updater { UpdateView(updater: updater).window(.updates, in: services.windows) }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .opensOnRequest()
        .commandsRemoved()

        Settings {
            SettingsView(services.settings) {
                AppLockSettings(services.lock)
            } updates: {
                UpdateRow(services: services)
            } agents: {
                AgentsTab(services: services)
            }
            .window(.settings, in: services.windows)
        }
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}

private extension Scene {
    /// Neither at launch nor after a restart: the saved state would have names of connections (D7).
    func opensOnRequest() -> some Scene { defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled) }

    /// Without the choice of macOS to put a text under each button: the toolbars already have text of their own, and it would be there twice.
    func hasOnlyIcons() -> some Scene { windowToolbarLabelStyle(fixed: .iconOnly) }
}

/// The window of one connection (WIN-1).
private struct WorkspaceWindow: View {
    let id: ConnectionConfig.ID?
    let services: AppServices

    var body: some View {
        if let id {
            content(id).window(.workspace(id), in: services.windows)
        }
    }

    @ViewBuilder private func content(_ id: ConnectionConfig.ID) -> some View {
        if let workspace = services.workspaces.all[id] {
            WorkspaceView(workspace: workspace).id(ObjectIdentifier(workspace))
        } else {
            // Only for the moment in which it closes.
            Palette.surface.color
        }
    }
}

/// Settings > CLI mode, with the reason why `makisql` cannot connect, if there is one.
private struct AgentsTab: View {
    let services: AppServices

    var body: some View {
        VStack(spacing: 0) {
            if let problem = services.agents.problem {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                    Image(systemName: Tone.danger.symbol).foregroundStyle(Palette.danger).accessibilityHidden(true)
                    Text("Agents can’t connect. \(problem)")
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Try again") { Task { await services.agents.start() } }
                }
                .font(.system(size: 12))
                .foregroundStyle(Palette.text)
                .padding(Spacing.medium)
                .background(Palette.danger.tint)
            }
            AgentSettingsView(services.agentSettings) { services.windows.show(.activity) }
        }
    }
}
