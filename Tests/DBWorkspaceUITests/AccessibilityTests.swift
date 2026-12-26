import AppKit
import DBCore
import DBDesign
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// What VoiceOver finds in the window (WIN-8).
extension WindowTests {
    @MainActor @Suite
    struct AccessibilityTests {
        private struct Element {
            let role: String, label: String, value: String
        }

        /// The elements of SwiftUI answer these messages without declaring the protocol.
        private func ask(_ object: NSObject, _ question: String) -> Any? {
            let selector = NSSelectorFromString(question)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }

        private func elements(in root: Any, depth: Int = 0) -> [Element] {
            guard depth < 60, let node = root as? NSObject else { return [] }
            let names = ["accessibilityLabel", "accessibilityTitle"].compactMap { ask(node, $0) }.map { ($0 as? NSAttributedString)?.string ?? "\($0)" }
            let value = ["accessibilityValue", "accessibilityValueDescription"].compactMap { ask(node, $0) }.first.map { "\($0)" } ?? ""
            let own = Element(role: ask(node, "accessibilityRole") as? String ?? "", label: names.first { !$0.isEmpty } ?? "", value: value)
            // AppKit does not name the arrows of a scroll bar.
            guard own.role != "AXScrollBar" else { return [] }
            // A list only gives its rows to someone who really uses them.
            let rows = (node as? NSTableView).map { table in (0..<min(table.numberOfRows, 40)).compactMap { table.numberOfColumns > 0 ? table.view(atColumn: 0, row: $0, makeIfNecessary: true) : nil } } ?? []
            return [own] + ((ask(node, "accessibilityChildren") as? [Any] ?? []) + rows).flatMap { elements(in: $0, depth: depth + 1) }
        }

        /// SwiftUI only builds the elements for someone who uses them.
        private func elements(of window: NSWindow) async throws -> [Element] {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
            try await Task.sleep(for: .milliseconds(300))
            return elements(in: try #require(window.contentView))
        }

        @Test func everyControlHasAName() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            fixture.edit { table.addRow() }
            fixture.workspace.perform(.toggleFilters)
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            let found = try await elements(of: hidden.window)
            let controls: Set = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXCheckBox", "AXRadioGroup", "AXRadioButton", "AXTable"]
            let unnamed = found.filter { controls.contains($0.role) && $0.label.isEmpty }
            // The search field of the sidebar only gives its prompt.
            #expect(unnamed.map(\.role) == ["AXTextField"])
            let labels = Set(found.map(\.label))
            for name in ["Tabs", "public.users, table", "Add row", "Export…", "Column", "Operator", "Value", "Rows of users", "Actions for email", "email", "Primary key", "1 change to save", "Discard"] {
                #expect(labels.contains(name), "\(name) is missing")
            }
            #expect(found.contains { $0.label == "public.users, table" && $0.value == "1 change not saved" })
            #expect(found.contains { $0.label == "Operator" && $0.value == "is equal to" })
        }

        @Test func everyControlOfADumpAndOfARestoreHasAName() async throws {
            let fixture = try Fixture(environment: .production), controls: Set = ["AXButton", "AXPopUpButton", "AXTextField", "AXCheckBox", "AXRadioGroup", "AXRadioButton"]
            try await fixture.start()
            fixture.workspace.askForDump(of: [fixture.ref("users")])
            let dump = try #require(fixture.workspace.transfers.sheet)
            let first = HiddenWindow(TransferSheet(sheet: dump, workspace: fixture.workspace), size: CGSize(width: 540, height: 600))
            let dumpElements = try await elements(of: first.window)
            for name in ["What", "Content", "Format", "users, table", "Select all", "Select none", "Save dump…"] { #expect(dumpElements.contains { $0.label == name }, "\(name) is missing") }
            fixture.workspace.transfers.closeSheet()

            _ = try await fixture.openDump()
            let restore = try #require(fixture.workspace.transfers.sheet)
            let second = HiddenWindow(TransferSheet(sheet: restore, workspace: fixture.workspace), size: CGSize(width: 540, height: 700))
            let restoreElements = try await elements(of: second.window)
            #expect(restoreElements.filter { controls.contains($0.role) && $0.label.isEmpty }.isEmpty)
            for name in ["Contents", "Name of the database", "Restore into “shop”"] { #expect(restoreElements.contains { $0.label == name }, "\(name) is missing") }
        }

        /// The file decides the order of its warnings, and a box that ends between two lines looks complete.
        @Test func aListOfWarningsSaysThatThereAreMore() async throws {
            func labels(_ count: Int) async throws -> [String] {
                let fixture = try Fixture()
                fixture.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres, objects: ["public.orders"], warnings: (1...count).map { "Line \($0): SET is not usual in a dump." }))
                _ = try await fixture.openDump(name: "shop.sql")
                let sheet = try #require(fixture.workspace.transfers.sheet)
                let hidden = HiddenWindow(TransferSheet(sheet: sheet, workspace: fixture.workspace), size: CGSize(width: 540, height: 700))
                return try await elements(of: hidden.window).flatMap { [$0.label, $0.value] }
            }
            let many = try await labels(9)
            #expect(many.contains("What to know about this file (9)") && many.contains { $0.contains("Scroll to read the rest") })
            let few = try await labels(1)
            #expect(few.contains("What to know about this file") && !few.contains { $0.contains("Scroll to read the rest") })
        }

        @Test func everyControlOfAQueryHasAName() async throws {
            let fixture = try Fixture()
            let query = try await fixture.query("SELECT * FROM users; SELECT * FROM nope")
            try await fixture.run(query)
            fixture.workspace.perform(.previousResult)
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            let found = try await elements(of: hidden.window)
            let controls: Set = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXTextArea", "AXTable"]
            #expect(found.filter { controls.contains($0.role) && $0.label.isEmpty }.isEmpty)
            let labels = Set(found.map(\.label))
            for name in ["Run", "Run all", "Save query…", "Query", "Height of the editor", "Results", "Statements", "SELECT nope", "Rows of SELECT users"] { #expect(labels.contains(name), "\(name) is missing") }
            #expect(found.contains { $0.label == "SELECT users" && $0.value == "Finished, 12 rows" })
            #expect(found.contains { $0.label == "SELECT nope" && $0.value == "Failed" })
        }

        @Test func aFailedConnectionAndAMissingDatabaseHaveAWayOut() async throws {
            let server = FakeServer()
            server.fail(.open, .authentication("Password authentication failed for user “app”."))
            let failed = try Fixture(server)
            failed.workspace.start()
            try await until { failed.workspace.catalog.objects.failure != nil }
            let labels = Set(try await elements(of: HiddenWindow(WorkspaceView(workspace: failed.workspace), size: CGSize(width: 1200, height: 800)).window).map(\.label))
            for name in ["Edit connection…", "Try again"] { #expect(labels.contains(name), "\(name) is missing in \(labels.sorted())") }

            let empty = try Fixture(engine: .mysql, database: nil)
            try await empty.start()
            let hidden = HiddenWindow(WorkspaceView(workspace: empty.workspace), size: CGSize(width: 1200, height: 800))
            _ = try await elements(of: hidden.window)
            let found = elements(in: try #require(hidden.window.contentView?.superview))
            #expect(found.contains { $0.label == "Choose a database…" })
            #expect(found.contains { $0.label == "Database" && $0.value == "Choose a database" })
        }

        @Test func theStructureDoesNotShowTheRows() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            #expect(try await elements(of: hidden.window).contains { $0.label == "Actions for email" })
            fixture.workspace.perform(.showStructure)
            let found = try await elements(of: hidden.window)
            #expect(!found.contains { $0.label == "Actions for email" })
            #expect(found.contains { $0.value == table.structureText || $0.label == table.structureText })
            #expect(!found.contains { $0.value == table.rowsText || $0.label == table.rowsText })
        }

        /// The end of an address can be what tells one server from another.
        @Test func aLongAddressIsWholeInTheUsualWindow() async throws {
            let fixture = try Fixture(environment: .production)
            var connection = fixture.workspace.connection
            connection.hosts = [HostPort(host: "shop-orders-db.cluster-c9akciq32.production.rds.amazonaws.com", port: 5432)]
            fixture.workspace.update(connection)
            try await fixture.start()
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1280, height: 800))
            _ = try await elements(of: hidden.window)
            let address = connection.hosts[0].host, frame = try #require(hidden.window.contentView?.superview)
            #expect(elements(in: frame).contains { $0.value == address })
            let needed = (address as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .subheadline)]).width
            #expect(needed <= ConnectionHeading.addressWidth(inWindowOf: 1280))
        }

        /// MODE-5
        @Test func theWindowSaysThatItsConnectionIsDangerous() async throws {
            for (access, isDangerous) in [(AgentAccess(read: .allow, update: .ask), false), (AgentAccess(read: .allow, update: .allow), true)] {
                let fixture = try Fixture(environment: .production)
                var connection = fixture.workspace.connection
                connection.agentAccess = access
                fixture.workspace.update(connection)
                try await fixture.start()
                let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
                _ = try await elements(of: hidden.window)
                let frame = try #require(hidden.window.contentView?.superview), labels = elements(in: frame).flatMap { [$0.label, $0.value] }
                #expect(labels.contains { $0.contains("Environment: Production") } && labels.contains { $0.hasPrefix("Dangerous") } == isDangerous)
            }
        }

        private let controls: Set = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioGroup", "AXRadioButton", "AXTable", "AXOutline"]

        @Test func everyControlOfAKeyHasAName() async throws {
            let fixture = try await Fixture.keys()
            let key = try await fixture.openKey("user:3:profile")
            key.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 1))
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            let found = try await elements(of: hidden.window)
            #expect(found.filter { controls.contains($0.role) && $0.label.isEmpty }.map(\.role) == ["AXTextField"])
            let labels = Set(found.map(\.label))
            for name in ["Keys", "session, group", "motd, string", "Refresh keys", "user:3:profile, hash", "Add field…", "Edit field…", "Delete field…", "Set expiration…", "Rename key…", "Delete key…", "Fields of user:3:profile"] { #expect(labels.contains(name), "\(name) is missing in \(labels.sorted())") }
            #expect(found.contains { $0.label == "session, group" && $0.value == "Collapsed, 30 keys" })
            #expect(found.contains { $0.label == "motd, string" && $0.value == "Does not expire, 56 B" })
        }

        @Test func everyControlOfAQuestionHasAName() async throws {
            let fixture = try await Fixture.keys()
            let key = try await fixture.openKey("user:3:profile")
            for kind in [KeyChange.Kind.newField, .expiration, .rename, .delete] {
                key.ask(kind)
                let hidden = HiddenWindow(KeyChangeView(change: try fixture.question()), size: CGSize(width: 560, height: 420))
                let found = try await elements(of: hidden.window)
                #expect(found.filter { controls.contains($0.role) && $0.label.isEmpty }.isEmpty, "\(kind)")
            }
        }

        @Test func everyControlOfACollectionHasAName() async throws {
            let fixture = try Fixture(FakeServer([.customers()]), engine: .mongodb)
            let table = try await fixture.open("customers")
            fixture.workspace.perform(.showDocuments)
            table.select(GridSelection(rows: [1]))
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            let found = try await elements(of: hidden.window)
            #expect(found.filter { controls.contains($0.role) && $0.label.isEmpty }.map(\.role) == ["AXTextField"])
            let labels = Set(found.map(\.label))
            for name in ["Documents", "Document 1", "Add document…", "Edit document…", "Duplicate documents", "Delete documents"] { #expect(labels.contains(name), "\(name) is missing in \(labels.sorted())") }
            fixture.workspace.perform(.edit)
            let sheet = HiddenWindow(DocumentEditorView(editor: try #require(table.documentEditor), name: "customers").environment(fixture.workspace), size: CGSize(width: 680, height: 560))
            let inside = try await elements(of: sheet.window)
            #expect(inside.filter { controls.contains($0.role) && $0.label.isEmpty }.isEmpty)
            #expect(inside.contains { $0.label == "Change document" })
        }

        @Test func openQuicklyHasNamesToo() async throws {
            let fixture = try Fixture()
            try await fixture.start()
            fixture.workspace.perform(.openQuickly)
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            let labels = Set(try await elements(of: hidden.window).map(\.label))
            for name in ["Open quickly", "Open a table, view, database or saved query", "users, Table"] { #expect(labels.contains(name), "\(name) is missing in \(labels.sorted())") }
        }

        @Test func theToolbarHasNamesToo() async throws {
            let fixture = try Fixture()
            let table = try await fixture.open()
            fixture.edit { table.addRow() }
            let hidden = HiddenWindow(WorkspaceView(workspace: fixture.workspace), size: CGSize(width: 1200, height: 800))
            _ = try await elements(of: hidden.window)
            let frame = try #require(hidden.window.contentView?.superview)
            let found = elements(in: frame), labels = Set(found.map(\.label))
            // The heading takes the place of the title, which other apps and the Window menu still need.
            #expect(found.contains { $0.value == fixture.workspace.connection.name } && hidden.window.title == fixture.workspace.connection.name)
            for name in ["Environment: Local", "Database", "Schema", "Connection: Connected", "Refresh", "New query", "Save 1", "Inspector"] { #expect(labels.contains(name), "\(name) is missing in \(labels.sorted())") }
        }
    }
}
