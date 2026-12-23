import DBConnectionsUI
import DBCore
import SwiftUI

/// Settings, agents and the lock, in the menu of the app.
struct AppItems: View {
    let services: AppServices

    var body: some View {
        let isLocked = services.lock.isContentHidden
        Button("Settings…", systemImage: "gearshape") { services.windows.show(.settings) }.keyboardShortcut(",").disabled(isLocked)
        Divider()
        if services.agents.problem != nil {
            Button("Agents can’t connect…", systemImage: "exclamationmark.triangle") { services.windows.show(.settings) }.disabled(isLocked)
        }
        if services.policies.alarm != nil {
            Button("Why agent access is paused…", systemImage: "exclamationmark.triangle") { services.windows.show(.settings) }.disabled(isLocked)
        }
        Toggle("Pause agent access", systemImage: "pause.circle", isOn: Binding { services.policies.policy.isPaused } set: { pause($0) })
            .disabled(isLocked || services.policies.loadProblem != nil)
        Divider()
        if isLocked {
            Button("Unlock…", systemImage: "lock.open") { Task { await services.lock.unlock() } }
        } else {
            Button("Lock now", systemImage: "lock", action: services.lock.lockNow)
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(!services.lock.isEnabled)
        }
    }

    /// Turning it off again needs Touch ID (SEC-2).
    private func pause(_ isPaused: Bool) {
        Task {
            do { try await services.policies.update { $0.isPaused = isPaused } } catch {
                await Notice(title: isPaused ? "Agent access was not paused" : "Agent access is still paused", message: error.localizedDescription).present()
            }
        }
    }
}

struct NewItems: View {
    let services: AppServices

    var body: some View {
        Group {
            // The button of the connections window has the same shortcut and does the same.
            Button("New connection", systemImage: "plus") { services.showConnections { $0.newConnection() } }.keyboardShortcut("n")
            Button("New connection from clipboard", systemImage: "doc.on.clipboard") { services.showConnections { $0.pasteConnectionString() } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        .disabled(services.lock.isContentHidden)
        Divider()
    }
}

/// What the list of connections does with its menu, for the selected connection or the one of the window in front.
struct ConnectionItems: View {
    let services: AppServices
    let selection: ConnectionConfig.ID?
    /// The connections window is the one in front.
    let isListInFront: Bool

    var body: some View {
        item("Open", "arrow.up.forward.square") { services.connections.open($0) }.keyboardShortcut("o").disabled(!isListInFront)
        item("Edit…", "pencil") { id in services.showConnections { $0.edit(id) } }
        item("Duplicate", "plus.square.on.square") { id in services.showConnections { model in Task { await model.duplicate(id) } } }
        Divider()
        item("Copy connection string", "doc.on.doc") { services.connections.copyConnectionString($0) }
        item("Copy with password…", "key") { id in services.showConnections { $0.copyConnectionStringWithPassword(id) } }
        Divider()
        item("Delete…", "trash") { id in services.showConnections { $0.delete(id) } }
    }

    private func item(_ title: String, _ symbol: String, _ action: @escaping (ConnectionConfig.ID) -> Void) -> some View {
        Button(title, systemImage: symbol) { if let selection { action(selection) } }
            // The form has to be answered first.
            .disabled(selection == nil || services.lock.isContentHidden || services.connections.form != nil)
    }
}

struct WindowItems: View {
    let services: AppServices

    var body: some View {
        Group {
            Button("Connections", systemImage: "cylinder.split.1x2") { services.windows.show(.connections) }.keyboardShortcut("0")
            Button("Agent activity", systemImage: "list.bullet.rectangle") { services.windows.show(.activity) }
        }
        .disabled(services.lock.isContentHidden)
    }
}

private extension AppServices {
    func showConnections(_ action: (ConnectionsModel) -> Void) {
        windows.show(.connections)
        action(connections)
    }
}
