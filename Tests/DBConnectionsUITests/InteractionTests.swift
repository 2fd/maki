import AppKit
import DBCore
import DBDesign
import SwiftUI
import Testing
@testable import DBConnectionsUI

/// A window that is never shown, driven with real events.
@MainActor
final class Harness {
    let window: NSWindow
    var content: NSView { window.contentView ?? NSView() }

    init(_ view: some View, size: CGSize) {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.layoutIfNeeded()
    }

    func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
        window.layoutIfNeeded()
    }

    func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags = [], keyCode: UInt16) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: keyCode) else { return false }
        if modifiers.contains(.command) || characters == "\r" || characters == "\u{1B}", window.performKeyEquivalent(with: event) { return true }
        if modifiers.contains(.command) { return false }
        window.firstResponder?.keyDown(with: event)
        return true
    }

    func paste() -> Bool { press("v", .command, keyCode: 9) }
    func pressReturn() { _ = press("\r", keyCode: 36) }

    /// SwiftUI gives its labels to the views of AppKit when something like VoiceOver asks for them.
    func turnAccessibilityOn() async {
        let selector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { NSApplication.shared.perform(selector, with: true as NSNumber, with: name as NSString) }
        await settle()
        _ = content.accessibilityChildren()
        await settle()
    }

    func field(_ label: String) -> NSTextField? {
        content.descendants(NSTextField.self).first { $0.cell?.accessibilityLabel() == label }
    }

    func contextMenu(row: Int, in table: NSTableView) -> NSMenu? {
        mouseEvent(.rightMouseDown, Self.point(row: row, in: table), 1).flatMap(table.menu(for:))
    }

    private static func point(row: Int, in table: NSTableView) -> NSPoint {
        let frame = table.rect(ofRow: row)
        return table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
    }

    private func mouseEvent(_ type: NSEvent.EventType, _ point: NSPoint, _ count: Int) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)
    }

    /// Everything that a view of AppKit shows as text.
    var visibleText: [String] {
        content.descendants(NSTextField.self).filter { !($0 is NSSecureTextField) }.map(\.stringValue)
            + content.descendants(NSTextView.self).filter { !($0.delegate is NSSecureTextField) }.map(\.string)
    }
}

extension WindowTests {
    @MainActor @Suite
    struct InteractionTests {
        private let window = CGSize(width: 860, height: 520)
        private let sheet = CGSize(width: 600, height: 1200)
        private let connections = [makeConnection("Alpha"), makeConnection("Beta"), makeConnection("Gamma", group: "Work")]

        @Test func theShortcutWorksWhereverTheFocusIs() async throws {
            let fixture = try await Fixture(connections)
            let harness = Harness(ConnectionList(model: fixture.model).background(PasteShortcut(action: fixture.model.handlePasteShortcut)), size: window)
            await harness.settle()
            fixture.clipboard = "postgres://ada:pw@db/shop"
            let table = try #require(harness.content.descendants(NSTableView.self).first)
            #expect(harness.window.firstResponder is NSTextView, "the search field starts with the focus")
            for responder in [harness.window.firstResponder, table, nil] {
                harness.window.makeFirstResponder(responder)
                #expect(harness.paste())
                #expect(fixture.model.form?.fields.server.host == "db")
                fixture.model.form?.cancel()
            }
            // Normal text belongs to the search field.
            harness.window.makeFirstResponder(harness.content.descendants(NSSearchField.self).first)
            fixture.clipboard = "alpha"
            #expect(!harness.paste())
            #expect(fixture.model.form == nil)
        }

        @Test func returnAndArrowsInTheSearchField() async throws {
            let fixture = try await Fixture(connections)
            let harness = Harness(ConnectionList(model: fixture.model), size: window)
            await harness.settle()
            let editor = try #require(harness.window.firstResponder as? NSTextView)
            editor.doCommand(by: #selector(NSResponder.moveDown))
            editor.doCommand(by: #selector(NSResponder.insertNewline))
            #expect(fixture.opened == ["Beta"])
            editor.insertText("gam", replacementRange: NSRange(location: NSNotFound, length: 0))
            editor.doCommand(by: #selector(NSResponder.insertNewline))
            #expect(fixture.opened == ["Beta", "Gamma"])
        }

        @Test func returnInTheListOpensOnce() async throws {
            let fixture = try await Fixture(connections)
            let harness = Harness(ConnectionList(model: fixture.model), size: window)
            await harness.settle()
            fixture.model.selection = try fixture.id("Beta")
            await harness.settle()
            let table = try #require(harness.content.descendants(NSTableView.self).first)
            harness.window.makeFirstResponder(table)
            harness.pressReturn()
            await harness.settle()
            #expect(fixture.opened == ["Beta"])
        }

        /// The drag itself is the one of SwiftUI. This is what makes it possible, and what stops it during a search.
        @Test func rowsCanBeDraggedUnlessThereIsASearch() async throws {
            let fixture = try await Fixture(connections)
            let harness = Harness(ConnectionList(model: fixture.model), size: window)
            await harness.settle()
            func canDrag() throws -> Bool {
                let table = try #require(harness.content.descendants(NSTableView.self).first)
                return (0..<table.numberOfRows).contains { table.canDragRows(with: [$0], at: NSPoint(x: 20, y: table.rect(ofRow: $0).midY)) }
            }
            #expect(try canDrag())
            fixture.model.searchText = "a"
            await harness.settle()
            #expect(try !canDrag())
        }

        @Test func theContextMenuHasEveryAction() async throws {
            let fixture = try await Fixture(connections)
            let harness = Harness(ConnectionList(model: fixture.model), size: window)
            await harness.settle()
            let table = try #require(harness.content.descendants(NSTableView.self).first)
            // The first row is the title of the section.
            let menu = harness.contextMenu(row: 1, in: table)
            #expect(menu?.items.filter { !$0.isSeparatorItem }.map(\.title)
                == ["Open", "Edit", "Duplicate", "CLI mode", "Safe mode", "Copy connection string", "Copy with password…", "Delete…"])
            let mode = menu?.items.first { $0.title == "CLI mode" }?.submenu
            mode.map { $0.delegate?.menuNeedsUpdate?($0) }
            #expect(mode?.items.map(\.title) == ["Read", "Update", "Delete"])
            // No action offers more than the one over it has.
            for (menu, title, options, current) in [(mode, "Read", ["Deny", "Ask", "Allow"], "Ask"), (mode, "Update", ["Deny", "Ask"], "Deny"), (mode, "Delete", ["Deny"], "Deny"),
                                                    (menu, "Safe mode", SafeMode.allCases.map(\.displayName), SafeMode.off.displayName)] {
                let submenu = menu?.items.first { $0.title == title }?.submenu
                submenu.map { $0.delegate?.menuNeedsUpdate?($0) }
                #expect(submenu?.items.map(\.title) == options && submenu?.items.filter { $0.state == .on }.map(\.title) == [current])
            }
        }

        /// The matrix of the CLI mode: lowering an action lowers the ones under it, and none can have more than the one over it.
        @Test func theMatrixKeepsTheOrderOfTheActions() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            #expect(form.fields.agentAccess == .readOnly && !form.raisesAgentAccess)
            form.fields.agentAccess[.delete] = .allow
            #expect(form.fields.agentAccess == .readOnly)
            for action in AgentAction.allCases { form.fields.agentAccess[action] = .allow }
            #expect(form.fields.agentAccess.isDangerous && form.raisesAgentAccess)
            form.fields.agentAccess[.read] = .ask
            #expect(form.fields.agentAccess == .readWrite && !form.fields.agentAccess.isDangerous)
            #expect(form.fields.agentAccess.explanation == "Agents can read, change and delete data. You approve each request.")
        }

        /// MODE-8
        @Test func theFormLimitsAgentsToWhatTheUserCanDo() async throws {
            let free = AgentAccess(read: .allow, update: .allow, delete: .ask), fixture = try await Fixture([makeConnection("Shop", access: free)])
            fixture.model.edit(try fixture.id("Shop"))
            let form = try #require(fixture.model.form)
            #expect(form.agentAccess == free && form.readOnlyReason == nil)
            form.fields.safeMode = .readOnly
            #expect(form.agentAccess == AgentAccess(read: .allow) && form.readOnlyReason == .safeMode)
            // Nothing was saved yet, so nothing is lost.
            form.fields.safeMode = .off
            #expect(form.agentAccess == free)

            fixture.sessions.set { $0.access = .readOnly }
            form.runTest()
            await wait(for: "the test ends") { if case .succeeded = form.testState { true } else { false } }
            #expect(form.agentAccess == AgentAccess(read: .allow) && form.readOnlyReason == .login)
            form.fields.hasAgentLogin = true
            #expect(form.readOnlyReason == nil)
            form.fields.hasAgentLogin = false
            form.runTest()
            await wait(for: "the test ends") { if case .succeeded = form.testState { true } else { false } }
            await form.save().value
            #expect(fixture.repository.all.first?.agentAccess == AgentAccess(read: .allow) && fixture.authorizations.isEmpty)
        }

        @Test func pastedPasswordsAreNeverOnScreen() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            let harness = Harness(ConnectionForm(form), size: sheet)
            await harness.turnAccessibilityOn()
            fixture.clipboard = "postgres://ada:hunter2@db.example.com/shop?sslpassword=hunter2"
            harness.window.makeFirstResponder(harness.field("Connection string"))
            #expect(harness.paste())
            await harness.settle()
            #expect(harness.visibleText.contains("db.example.com"))
            #expect(!harness.visibleText.contains { $0.contains("hunter2") })
            form.visibleSecrets = [.password]
            await harness.settle()
            #expect(harness.visibleText.contains("hunter2"))
            form.focusRequest = .password
            await harness.settle()
            let editor = try #require(harness.field("Password")?.currentEditor() as? NSTextView)
            #expect(!editor.isAutomaticSpellingCorrectionEnabled && !editor.isContinuousSpellCheckingEnabled && !editor.isAutomaticQuoteSubstitutionEnabled)

            fixture.clipboard = "postgres://ada:swordfish@db.example.com:99999/shop"
            form.pasteAnother()
            await harness.settle()
            #expect(harness.paste())
            await harness.settle()
            #expect(!harness.visibleText.contains { $0.contains("swordfish") })
            form.isPasteTextVisible = true
            await harness.settle()
            #expect(harness.visibleText.contains { $0.contains("swordfish") })
        }

        @Test func returnInThePasteFieldDoesNotSaveBeforeTheUserLooks() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            let harness = Harness(ConnectionForm(form), size: sheet)
            await harness.turnAccessibilityOn()
            harness.window.makeFirstResponder(harness.field("Connection string"))
            for character in "redis://cache:6380" { (harness.window.firstResponder as? NSTextView)?.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            #expect(form.pasteText == "redis://cache:6380" && form.fields.server.host == "cache")
            harness.pressReturn()
            await harness.settle()
            #expect(form.paste != .none && form.fields.server.host == "cache")
            #expect(fixture.repository.all.isEmpty && fixture.model.form != nil)
            harness.pressReturn()
            await wait(for: "the save") { fixture.model.form == nil }
            #expect(fixture.repository.all.count == 1)
        }

        @Test func everyFieldHasALabel() async throws {
            let form = try await Fixture().form()
            form.fields.server.usesSSH = true
            form.fields.server.tlsMode = .verifyFull
            form.fields.server.parameters = [.init(key: "sslpassword", value: "x"), .init(key: "application_name", value: "y")]
            let harness = Harness(ConnectionForm(form), size: CGSize(width: 600, height: 1500))
            await harness.turnAccessibilityOn()
            let labels = harness.content.descendants(NSTextField.self).filter(\.isEditable).map { $0.cell?.accessibilityLabel() ?? "" }
            #expect(labels == ["Connection string", "Name", "Host", "Port", "User", "Password", "Database", "Group", "CA certificate", "SSH host", "SSH port",
                               "SSH user", "SSH key", "Parameter name", "Value of sslpassword", "Parameter name", "Value of application_name", "Alias"])
        }

        @Test(arguments: [
            (ServiceKind.sqlite, ["File"]),
            (.d1, ["Account ID", "Database ID", "Token", "Agent token"]),
            (.turso, ["Host", "Port", "Token", "Encryption key", "Agent token"]),
            (.bigquery, ["Project", "Dataset", "Region", "Billing project", "Service account", "Limit per query"]),
            (.memcached, ["Host", "Port"]),
        ])
        func eachServiceHasOnlyItsFields(_ kind: ServiceKind, _ fields: [String]) async throws {
            let form = try await Fixture().form()
            form.change(to: kind)
            form.fields.server.usesEncryptionKey = true
            form.fields.server.login.impersonates = true
            form.fields.hasAgentLogin = true
            let harness = Harness(ConnectionForm(form), size: CGSize(width: 600, height: 1600))
            await harness.turnAccessibilityOn()
            let labels = harness.content.descendants(NSTextField.self).filter(\.isEditable).map { $0.cell?.accessibilityLabel() ?? "" }
            #expect(Set(labels) == Set(["Connection string", "Name", "Group", "Alias"] + fields))
        }

        @Test func whatIsMissingGetsTheFocusOnScreen() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            let harness = Harness(ConnectionForm(form), size: CGSize(width: 600, height: 420))
            await harness.turnAccessibilityOn()
            fixture.clipboard = "CLOUDFLARE_ACCOUNT_ID=\(Samples.account)\nCLOUDFLARE_DATABASE_ID=\(Samples.database)"
            #expect(harness.paste())
            await harness.settle()
            #expect(harness.field("Token")?.currentEditor() != nil)
        }

        @Test func keysAreNeverOnScreen() async throws {
            let folder = try TemporaryFolder(), form = try await Fixture().form()
            await form.take(.file(try folder.file("key.json", Samples.keyFile))).value
            let harness = Harness(ConnectionForm(form), size: CGSize(width: 600, height: 1600))
            await harness.turnAccessibilityOn()
            #expect(harness.visibleText.contains("acme-analytics"))
            #expect(!harness.visibleText.contains { $0.contains("PRIVATE") || $0.contains("MIG") })
        }

        @Test func escapeCancelsTheForm() async throws {
            let fixture = try await Fixture()
            let harness = Harness(ConnectionForm(try fixture.form()), size: sheet)
            await harness.turnAccessibilityOn()
            _ = harness.press("\u{1B}", keyCode: 53)
            await harness.settle()
            #expect(fixture.model.form == nil)
        }

        @Test func theModelMovesTheFocus() async throws {
            let fixture = try await Fixture()
            let form = try fixture.form()
            let harness = Harness(ConnectionForm(form), size: sheet)
            await harness.turnAccessibilityOn()
            form.save()
            await harness.settle()
            #expect(harness.field("Host")?.currentEditor() != nil)
            for (field, label) in [(FormField.password, "Password"), (.name, "Name"), (.alias, "Alias"), (.connectionString, "Connection string")] {
                form.focusRequest = field
                await harness.settle()
                #expect(harness.field(label)?.currentEditor() != nil, "\(label)")
            }
        }
    }
}
