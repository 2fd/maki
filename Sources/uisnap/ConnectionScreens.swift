import DBAgent
import DBApprovalUI
import DBConnectionsUI
import DBCore
import DBDemo
import DBStore
import Foundation
import SwiftUI

/// The connections window, its form and the settings.
@MainActor
func drawConnections(in studio: Studio) async throws {
    let size = CGSize(width: 860, height: 560)
    if studio.wants("connections") {
        let model = try await makeConnections(DemoData.connections)
        try await studio.draw("connections", size: size) { ConnectionsView(model) }
        model.searchText = "production"
        try await studio.draw("connections-search", size: size) { ConnectionsView(model) }
        let empty = try await makeConnections([])
        try await studio.draw("connections-empty", size: size) { ConnectionsView(empty) }
    }
    if studio.wants("form") {
        let form = CGSize(width: 600, height: 980)
        let new = try await makeConnections([])
        new.newConnection(from: "postgres://shop_app:p@ss/w0rd@db.staging.example.com:5432/shop?sslmode=require&application_name=shop")
        if let model = new.form { try await studio.draw("form-pasted", size: form) { ConnectionForm(model) } }
        let blank = try await makeConnections([])
        blank.newConnection()
        if let model = blank.form { try await studio.draw("form-new", size: form) { ConnectionForm(model) } }
        let saved = try await makeConnections(DemoData.connections)
        saved.edit(DemoData.connections[2].id)
        if let model = saved.form { try await studio.draw("form-edit", size: form) { ConnectionForm(model) } }
        let dangerous = try await makeConnections(DemoData.connections)
        if let id = DemoData.connections.first(where: \.agentAccess.isDangerous)?.id { dangerous.edit(id) }
        if let model = dangerous.form { try await studio.draw("form-dangerous", size: form) { ConnectionForm(model) } }
    }
    if studio.wants("settings") {
        let vault = ConnectionVault(backend: InMemoryVaultBackend()), authenticator = BiometricAuthenticator { StillContext() }
        let policies = AgentPolicyStore(vault: vault, authenticator: authenticator)
        await policies.load()
        let lock = AppLock(vault: vault, policies: policies, authenticator: authenticator), settings = makeSettings()
        let agents = AgentSettingsModel(store: policies, tool: CommandLineTool(executable: URL(filePath: "/Applications/\(AppIdentity.appName).app/Contents/Helpers/\(AppIdentity.cliName)")))
        try await studio.draw("settings-general", size: CGSize(width: 540, height: 460)) { GeneralSettings(settings) { AppLockSettings(lock) } }
        try await studio.draw("settings-editor", size: CGSize(width: 540, height: 460)) { EditorSettings(settings) }
        try await studio.draw("settings-agents", size: CGSize(width: 540, height: 920)) { AgentSettingsView(agents) {} }
        await policies.pause(because: AgentAlarm(.readChangedDatabase, connectionName: "Shop storefront", requestID: UUID()))
        try await studio.draw("settings-agents-alarm", size: CGSize(width: 540, height: 1_000)) { AgentSettingsView(agents) {} }
    }
}

@MainActor
func makeConnections(_ connections: [ConnectionConfig]) async throws -> ConnectionsModel {
    let repository = ConnectionRepository(vault: ConnectionVault(backend: InMemoryVaultBackend())) { _ in true }
    await repository.load()
    for connection in connections { try await repository.add(connection) }
    let model = ConnectionsModel(repository: repository, sessions: DemoSessionProvider(), onOpen: { _ in }, onDelete: { _ in })
    model.selection = connections.dropFirst(2).first?.id
    return model
}

/// Preferences that nobody else sees.
@MainActor
func makeSettings() -> AppSettings {
    let name = "uisnap"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    return AppSettings(defaults: defaults)
}
