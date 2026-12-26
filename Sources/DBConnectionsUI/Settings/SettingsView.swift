import DBStore
import SwiftUI

/// The content of the settings window. The lock section and the Agents tab belong to other modules.
public struct SettingsView<Lock: View, Agents: View>: View {
    private let settings: AppSettings
    private let lock: Lock
    private let agents: Agents

    public init(_ settings: AppSettings, @ViewBuilder lock: () -> Lock, @ViewBuilder agents: () -> Agents) {
        self.settings = settings
        self.lock = lock()
        self.agents = agents()
    }

    public var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings(settings) { lock } }
            Tab("Editor", systemImage: "chevron.left.forwardslash.chevron.right") { EditorSettings(settings) }
            Tab("CLI mode", systemImage: "terminal") { agents }
        }
        .frame(width: 540)
        .frame(minHeight: 420, idealHeight: 460)
    }
}
