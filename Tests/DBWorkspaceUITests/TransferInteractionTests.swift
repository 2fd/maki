import AppKit
import DBCore
import DBDesign
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// The real views of dumps and restores in windows that are never shown.
extension WindowTests {
    @MainActor @Suite
    struct TransferInteractionTests {
        private let tables = [FakeTable.users(), .users(3, name: "orders"), .users(3, name: "products")]

        /// The rows of the sidebar are a title and then the tables by name.
        @Test func severalTablesOfTheSidebarCanBeSelected() async throws {
            let fixture = try Fixture(FakeServer(tables))
            try await fixture.open("orders")
            let window = try await NSWindow.hidden(fixture)
            let list = try #require(window.contentView?.views(NSTableView.self).first { $0.numberOfRows == 4 })
            #expect(list.allowsMultipleSelection && list.selectedRowIndexes == [1])
            // As with ⌘ and a click: it opens nothing, and stays.
            list.selectRowIndexes([1, 3], byExtendingSelection: false)
            try await Task.sleep(for: .milliseconds(150))
            #expect(list.selectedRowIndexes == [1, 3])
            #expect(fixture.workspace.tabs.map(\.model.title) == ["orders"])
            // One is what a click opens.
            list.selectRowIndexes([2], byExtendingSelection: false)
            try await until { fixture.workspace.tabs.count == 2 }
            #expect(fixture.workspace.selectedTab?.model.title == "products" && fixture.workspace.tabs.last?.isPreview == true)
            // Another tab in front takes the selection with it.
            list.selectRowIndexes([1, 3], byExtendingSelection: false)
            try await Task.sleep(for: .milliseconds(150))
            fixture.workspace.perform(.previousTab)
            try await until { list.selectedRowIndexes == [1] }
        }

        @Test func theBarFollowsWhatRuns() async throws {
            let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
            try await fixture.open("orders")
            let window = try await NSWindow.hidden(fixture)
            func bars() -> Int { window.contentView?.views(NSProgressIndicator.self).filter { $0.style == .bar }.count ?? 0 }
            #expect(bars() == 0)
            let transfer = try await dumpWithoutSheet(fixture)
            try await until { bars() == 1 }
            gate.open()
            try await transfer.settled()
            try await until { bars() == 0 }
            #expect(fixture.workspace.transfers.all.count == 1)
        }

        /// Three that ended later must not push it away, with its progress and its button.
        @Test func whatRunsStaysInSight() async throws {
            let fixture = try Fixture(FakeServer(tables)), gate = fixture.dumps.hold(.dump)
            try await fixture.open("orders")
            let window = try await NSWindow.hidden(fixture)
            let running = try await dumpWithoutSheet(fixture, to: "large.dump")
            try await until { fixture.dumps.state.withLock { $0.gates.isEmpty } }
            for name in ["1.dump", "2.dump", "3.dump"] { try await dumpWithoutSheet(fixture, to: name).settled() }
            try await Task.sleep(for: .milliseconds(300))
            let bar = try #require(window.contentView?.views(NSProgressIndicator.self).first { $0.style == .bar })
            // What a view does not clip is part of the visible rectangle too, so it can be larger.
            #expect(running.isRunning && bar.visibleRect.contains(bar.bounds), "\(bar.visibleRect)")
            gate.open()
            try await running.settled()
        }

        /// The panel is a sheet of the window that gets the restore.
        @Test func thePanelForTheFileKnowsItsWindow() async throws {
            let fixture = try Fixture(FakeServer(tables)), window = try await NSWindow.hidden(fixture)
            try await fixture.start()
            fixture.workspace.perform(.restore)
            try await until { fixture.files.questions == 1 }
            #expect(fixture.files.window === window)
        }

        /// A sheet of a hidden window would be a window on the screen.
        private func dumpWithoutSheet(_ fixture: Fixture, to name: String = "shop.dump") async throws -> Transfer {
            fixture.workspace.transfers.dump(DumpRequest(format: .postgresCustom), database: "shop", to: fixture.folder.url.appending(path: name))
            return try #require(fixture.workspace.transfers.all.last)
        }
    }
}
