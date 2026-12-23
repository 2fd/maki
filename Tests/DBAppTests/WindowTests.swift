import AppKit
import DBCore
import DBStore
import Testing
@testable import DBApp
@testable import DBConnectionsUI
@testable import DBWorkspaceUI

/// The windows and the workspaces behind them (WIN-1, LOCK-3, LOCK-7). The ones here are never on screen.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct WindowTests {
    @MainActor
    private final class Opened { var windows: [WindowID] = [] }

    private func connect(_ windows: Windows) -> Opened {
        let opened = Opened()
        windows.connect { opened.windows.append($0) }
        return opened
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func windowsWaitUntilTheAppIsUnlocked() async throws {
        let app = try await AppFixture([makeConnection()], isLocked: true), windows = app.services.windows, opened = connect(windows)
        await app.services.start()
        #expect(app.services.lock.isContentHidden && app.curtain.isLowered)
        windows.show(.connections)
        windows.show(.activity)
        windows.show(.connections)
        #expect(opened.windows.isEmpty)
        #expect(await app.services.lock.unlock())
        try await eventually("they open") { opened.windows == [.activity, .connections] }
        #expect(windows.waiting.isEmpty && !app.curtain.isLowered)
    }

    @Test func followsAWindowUntilItCloses() async throws {
        let app = try await AppFixture(), windows = app.services.windows, window = makeWindow()
        var closed: [WindowID] = []
        windows.onClose = { closed.append($0) }
        #expect(!windows.hasOpen)
        windows.attach(window, as: .settings)
        windows.attach(window, as: .settings)
        #expect(windows.hasOpen && windows.window(.settings) === window && !window.isRestorable)
        window.close()
        #expect(!windows.hasOpen && closed == [.settings])
        windows.close(.settings)
        #expect(closed == [.settings])
    }

    @Test func eachConnectionHasOneWorkspace() async throws {
        let shop = makeConnection(), other = makeConnection("Other"), app = try await AppFixture([shop, other]), services = app.services, opened = connect(services.windows)
        await services.start()
        await services.connections.load()
        services.connections.open(shop.id)
        let first = try #require(services.workspaces.all[shop.id])
        services.connections.open(shop.id)
        services.connections.open(other.id)
        #expect(services.workspaces.all.count == 2 && services.workspaces.all[shop.id] === first)
        #expect(opened.windows == [.workspace(shop.id), .workspace(shop.id), .workspace(other.id)])

        // Closing the window ends its workspace, and the next one is new.
        let window = makeWindow()
        services.windows.attach(window, as: .workspace(shop.id))
        window.close()
        #expect(services.workspaces.all[shop.id] == nil && services.workspaces.all.count == 1)
        services.connections.open(shop.id)
        #expect(services.workspaces.all[shop.id] !== first)
    }

    @Test func workspacesFollowTheirConnection() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop]), services = app.services
        await services.start()
        await services.connections.load()
        services.connections.open(shop.id)
        var edited = shop
        edited.name = "Shop 2"
        try await services.connections.repository.update(edited)
        try await eventually("it has the new name") { services.workspaces.all[shop.id]?.connection.name == "Shop 2" }
    }

    /// The button of a workspace that cannot connect.
    @Test func aWorkspaceOpensTheFormOfItsConnection() async throws {
        let shop = makeConnection(), app = try await AppFixture([shop]), services = app.services, opened = connect(services.windows)
        await services.start()
        await services.connections.load()
        services.workspaces.open(shop)
        let edit = try #require(services.workspaces.all[shop.id]?.editConnection)
        edit()
        #expect(opened.windows == [.connections] && services.connections.form != nil)
    }
}
