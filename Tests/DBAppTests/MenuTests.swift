import AppKit
import DBCore
import DBStore
import SwiftUI
import Testing
@testable import DBApp
@testable import DBConnectionsUI
@testable import DBWorkspaceUI

/// The items of the menu bar, locked and unlocked (WIN-8, LOCK-3). `NSHostingMenu` makes a real menu that nobody sees.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct MenuTests {
    private func items(of view: some View) -> [String: NSMenuItem] {
        let menu = NSHostingMenu(rootView: view)
        menu.update()
        return Dictionary(menu.items.filter { !$0.isSeparatorItem }.map { ($0.title, $0) }) { first, _ in first }
    }

    private func everything(_ services: AppServices, selection: ConnectionConfig.ID?) -> [String: NSMenuItem] {
        items(of: Group {
            AboutItem(services: services)
            AppItems(services: services)
            NewItems(services: services)
            ConnectionItems(services: services, selection: selection, isListInFront: true)
            WindowItems(services: services)
        })
    }

    private func enabled(_ items: [String: NSMenuItem]) -> Set<String> { Set(items.filter(\.value.isEnabled).keys) }

    private let always: Set = ["About \(AppIdentity.appName)", "Settings…", "Pause agent access", "New connection", "New connection from clipboard", "Connections", "Agent activity"]
    private let forConnections: Set = ["Open", "Edit…", "Duplicate", "Copy connection string", "Copy with password…", "Delete…"]

    @Test func beforeTheVaultIsReadOnlyUnlockWorks() async throws {
        let app = try await AppFixture([makeConnection()])
        #expect(enabled(everything(app.services, selection: UUID())) == ["Unlock…"])
    }

    /// The app was called “Database” once. Now that is only what a server has, and a title says it in lowercase.
    @Test func noItemHasTheOldNameOfTheApp() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop])
        await app.services.start()
        app.services.workspaces.open(shop)
        let menus = everything(app.services, selection: shop.id).merging(items(of: FileItems(workspace: app.services.workspaces.all[shop.id], isDisabled: false))) { first, _ in first }
        #expect(menus["About \(AppIdentity.appName)"] != nil && menus["Switch database…"] != nil)
        #expect(menus.keys.filter { $0.contains("Database") } == [])
        #expect(AppIdentity.appName.hasPrefix("Maki") && AppIdentity.bundleIdentifier.hasPrefix("dev.frami.maki"))
        #expect(QuitQuestion(dumps: 1)?.title == "Quit \(AppIdentity.appName)?")
    }

    @Test func whileLockedOnlyUnlockWorks() async throws {
        let shop = makeConnection("Secret client"), app = try await AppFixture([shop], isLocked: true)
        await app.services.start()
        var items = everything(app.services, selection: shop.id)
        #expect(enabled(items) == ["Unlock…"] && items["Lock now"] == nil)
        #expect(!items.keys.contains { $0.contains("Secret") })

        #expect(await app.services.lock.unlock())
        items = everything(app.services, selection: shop.id)
        #expect(enabled(items).isSuperset(of: always.union(forConnections).union(["Lock now"])) && items["Unlock…"] == nil)
        app.services.lock.lockNow()
        #expect(enabled(everything(app.services, selection: shop.id)) == ["Unlock…"])
    }

    @Test func withoutALockThereIsNothingToLock() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop])
        await app.services.start()
        let items = everything(app.services, selection: shop.id)
        #expect(enabled(items).isSuperset(of: always.union(forConnections)) && items["Lock now"]?.isEnabled == false && items["Unlock…"] == nil)
        #expect(items["Pause agent access"]?.state == .off)
        #expect(items["Settings…"]?.keyEquivalent == "," && items["Connections"]?.keyEquivalent == "0" && items["New connection"]?.keyEquivalent == "n")
        #expect(items["Lock now"]?.keyEquivalentModifierMask == [.command, .control])
    }

    /// `WorkspaceMenus` gives them no workspace while the app is locked.
    @Test func dumpsNeedAWindowInFront() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop])
        await app.services.start()
        app.services.workspaces.open(shop)
        #expect(enabled(items(of: FileItems(workspace: app.services.workspaces.all[shop.id], isDisabled: false))).isSuperset(of: ["Dump…", "Restore…"]))
        let locked = items(of: FileItems(workspace: nil, isDisabled: true))
        #expect(locked["Dump…"] != nil && locked["Restore…"] != nil && enabled(locked).isEmpty)
    }

    /// They go where macOS has what imports and exports.
    @Test func dumpsFollowTheExport() {
        let menu = NSHostingMenu(rootView: FileItems(workspace: nil, isDisabled: false))
        menu.update()
        let titles = menu.items.map(\.title), export = titles.firstIndex(of: "Export…")
        #expect(export.map { Array(titles[$0...].prefix(3)) } == ["Export…", "Dump…", "Restore…"])
    }

    @Test func connectionItemsNeedAConnectionAndNoForm() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop]), services = app.services
        await services.start()
        await services.connections.load()
        #expect(enabled(items(of: ConnectionItems(services: services, selection: nil, isListInFront: true))).isEmpty)
        // From the window of a connection, “Open” has nothing to open.
        #expect(enabled(items(of: ConnectionItems(services: services, selection: shop.id, isListInFront: false))) == forConnections.subtracting(["Open"]))
        services.connections.edit(shop.id)
        #expect(services.connections.form != nil)
        #expect(enabled(items(of: ConnectionItems(services: services, selection: shop.id, isListInFront: true))).isEmpty)
    }
}
