import DBCore
import DBStore
import Foundation
import Testing
@testable import DBConnectionsUI

@MainActor @Suite
struct ConnectionsModelTests {
    private func fixture() async throws -> Fixture {
        try await Fixture([
            makeConnection("Zeta", host: "zeta.example.com", group: "Work"),
            makeConnection("alpha 10", host: "ten.example.com", group: "Work"),
            makeConnection("Alpha 2", engine: .redis, host: "two.example.com", database: "0", environment: .production, group: "Home"),
            makeConnection("Loose", engine: .mongodb, host: "loose.example.com", database: "events"),
        ])
    }

    @Test func connectionsKeepTheOrderOfTheUserInEachGroup() async throws {
        let fixture = try await fixture()
        #expect(fixture.model.sections.map(\.group) == [nil, "Home", "Work"])
        #expect(fixture.model.sections.map { $0.connections.map(\.name) } == [["Loose"], ["Alpha 2"], ["Zeta", "alpha 10"]])
        #expect(fixture.model.selection == (try fixture.id("Loose")))
    }

    @Test func draggingARowSavesTheOrder() async throws {
        let fixture = try await Fixture(["A", "B", "C"].map { makeConnection($0, group: "Work") } + [makeConnection("Other", group: "Home")])
        func names() -> [String] { fixture.model.sections.last?.connections.map(\.name) ?? [] }
        let others = fixture.repository.all.filter { $0.group != "Work" }
        let saving = fixture.model.move([0], to: 3, in: try #require(fixture.model.sections.last))
        #expect(names() == ["B", "C", "A"], "at once, and not when it is saved")
        await saving.value
        #expect(names() == ["B", "C", "A"] && fixture.repository.all.filter { $0.group == "Work" }.map(\.name) == ["B", "C", "A"])
        #expect(fixture.repository.all.filter { $0.group != "Work" } == others && fixture.authorizations.isEmpty)
        // It is there in the next launch.
        let reopened = ConnectionRepository(vault: ConnectionVault(backend: fixture.vault)) { _ in false }
        await reopened.load()
        #expect(reopened.all == fixture.repository.all)
        // What could not be saved goes back.
        fixture.vault.error.withLock { $0 = .accessDenied }
        await fixture.model.move([2], to: 0, in: try #require(fixture.model.sections.last)).value
        #expect(names() == ["B", "C", "A"] && fixture.model.failure == VaultError.accessDenied.localizedDescription)
        // Only with all the rows in sight.
        #expect(fixture.model.canReorder)
        fixture.model.searchText = "b"
        #expect(!fixture.model.canReorder)
    }

    @Test(arguments: [("zeta", ["Zeta"]), ("WORK", ["Zeta", "alpha 10"]), ("alpha work", ["alpha 10"]), ("mongo", ["Loose"]), ("production", ["Alpha 2"]),
                      ("two.example", ["Alpha 2"]), ("events", ["Loose"]), ("  ", ["Loose", "Alpha 2", "Zeta", "alpha 10"]), ("nothing", []), ("hunter2", [])])
    func search(_ text: String, _ names: [String]) async throws {
        let model = try await fixture().model!
        model.searchText = text
        #expect(model.sections.flatMap(\.connections).map(\.name) == names)
        #expect(model.selection == model.sections.first?.connections.first?.id)
    }

    @Test func theSelectionMovesWithinTheResults() async throws {
        let fixture = try await fixture()
        let model = fixture.model!
        model.moveSelection(by: -1)
        #expect(model.selection == (try fixture.id("Loose")))
        for name in ["Alpha 2", "Zeta", "alpha 10", "alpha 10"] {
            model.moveSelection(by: 1)
            #expect(model.selection == (try fixture.id(name)))
        }
        model.searchText = "nothing"
        model.moveSelection(by: 1)
        #expect(model.selection == nil)
        model.open(model.selection)
        #expect(fixture.opened.isEmpty)
    }

    @Test func openingUsesTheSavedConnection() async throws {
        let fixture = try await fixture()
        fixture.model.open(try fixture.id("Zeta"))
        fixture.model.open(UUID())
        #expect(fixture.opened == ["Zeta"])
    }

    @Test func duplicatesAreSelected() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .readWrite)])
        await fixture.model.duplicate(try fixture.id("Shop"))
        let copy = try #require(fixture.repository.all.first { $0.name == "Shop copy" })
        #expect(fixture.model.selection == copy.id)
        #expect(copy.alias == "shop-2" && copy.agentAccess == .readOnly)
        fixture.vault.error.withLock { $0 = .accessDenied }
        await fixture.model.duplicate(copy.id)
        #expect(fixture.model.failure == VaultError.accessDenied.localizedDescription)
        #expect(fixture.repository.all.count == 2)
    }

    /// SEC-2
    @Test func theMenuGivesAgentsMoreAccessOnlyWithTheUser() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .readOnly), makeConnection("Blog")])
        let id = try fixture.id("Shop"), others = fixture.repository.all.filter { $0.id != id }
        fixture.confirms = false
        await fixture.model.setPermission(.ask, for: .update, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == .readOnly && fixture.authorizations.count == 1)
        #expect(fixture.model.failure == nil && fixture.model.notice == "Shop was not changed")
        fixture.confirms = true
        await fixture.model.setPermission(.ask, for: .update, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == AgentAccess(read: .ask, update: .ask) && fixture.authorizations.count == 2)
        // Less access, or the same, asks nothing.
        await fixture.model.setPermission(.ask, for: .update, of: id)
        await fixture.model.setPermission(.deny, for: .read, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == .off && fixture.authorizations.count == 2)
        #expect(fixture.repository.all.filter { $0.id != id } == others)
    }

    /// MODE-8: it lowers the permissions by itself, asks nothing, and they cannot go up again.
    @Test func aReadOnlySafeModeTakesTheChangesFromAgents() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: AgentAccess(read: .allow, update: .allow, delete: .ask))])
        let id = try fixture.id("Shop")
        await fixture.model.setSafeMode(.readOnly, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == AgentAccess(read: .allow))
        await fixture.model.setPermission(.ask, for: .update, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == AgentAccess(read: .allow) && fixture.authorizations.isEmpty)
        #expect(fixture.repository.connection(id)?.agentLimit(of: .update) == .deny && fixture.repository.connection(id)?.agentLimit(of: .read) == .allow)
        // Being able to change again does not give it back to them.
        await fixture.model.setSafeMode(.off, of: id)
        #expect(fixture.repository.connection(id)?.agentAccess == AgentAccess(read: .allow))
    }

    /// WIN-10
    @Test func agentsThatLogInAsAReadOnlyUserLoseTheirWriteAccess() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .readWrite), makeConnection("Blog", access: .readWrite)])
        let id = try fixture.id("Shop"), seen = try #require(fixture.repository.connection(id))
        await fixture.model.limitAgents(of: seen)
        #expect(fixture.repository.connection(id)?.agentAccess == .readOnly)
        #expect(fixture.repository.connection(try fixture.id("Blog"))?.agentAccess == .readWrite)
        // The window saw another user than the one that the connection has now.
        for action in [AgentAction.update, .delete] { await fixture.model.setPermission(.ask, for: action, of: id) }
        var old = seen
        old.username = "somebody_else"
        await fixture.model.limitAgents(of: old)
        #expect(fixture.repository.connection(id)?.agentAccess == .readWrite)
    }

    @Test func theMenuChangesTheSafeMode() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        let id = try fixture.id("Shop"), before = try #require(fixture.repository.connection(id))
        await fixture.model.setSafeMode(.readOnly, of: id)
        var expected = before
        expected.safeMode = .readOnly
        #expect(fixture.repository.connection(id) == expected && fixture.authorizations.isEmpty)
        await fixture.model.setSafeMode(.off, of: UUID())
        fixture.vault.error.withLock { $0 = .accessDenied }
        await fixture.model.setSafeMode(.off, of: id)
        #expect(fixture.repository.connection(id)?.safeMode == .readOnly && fixture.model.failure == VaultError.accessDenied.localizedDescription)
    }

    @Test func deletingAsksFirst() async throws {
        let fixture = try await fixture()
        let id = try fixture.id("Loose")
        fixture.model.delete(id)
        let question = try #require(fixture.model.question)
        #expect(question.isDestructive && question.title.contains("Loose"))
        #expect(fixture.repository.all.count == 4)
        await fixture.model.confirm(question)
        #expect(fixture.model.question == nil)
        #expect(fixture.repository.connection(id) == nil && fixture.deleted == [id])
        #expect(fixture.model.selection == (try fixture.id("Alpha 2")))
    }

    @Test func aFailedDeletionDoesNotCleanUp() async throws {
        let fixture = try await fixture()
        fixture.vault.error.withLock { $0 = .unavailable("busy") }
        fixture.model.delete(try fixture.id("Loose"))
        await fixture.model.confirm(try #require(fixture.model.question))
        #expect(fixture.deleted.isEmpty && fixture.repository.all.count == 4 && fixture.model.failure != nil)
    }

    // MARK: Clipboard (CON-7)

    @Test func copyingLeavesThePasswordOut() async throws {
        var connection = makeConnection("Shop", password: "hunter2")
        connection.options = ["sslpassword": "swordfish", "application_name": "web"]
        connection.ssh = SSHConfig(host: "bastion")
        let fixture = try await Fixture([connection])
        fixture.model.copyConnectionString(connection.id)
        let copied = try #require(fixture.copied.first)
        #expect(!copied.text.contains("hunter2") && !copied.text.contains("swordfish") && copied.text.contains("application_name=web"))
        #expect(!copied.isSecret)
        #expect(fixture.model.notice == "Connection string copied without the password and the SSH tunnel")
        #expect(fixture.model.question == nil)
    }

    @Test func thePasswordIsCopiedAfterAQuestion() async throws {
        let fixture = try await Fixture([makeConnection("Shop", password: "hunter2")])
        fixture.model.copyConnectionStringWithPassword(try fixture.id("Shop"))
        #expect(fixture.copied.isEmpty)
        let question = try #require(fixture.model.question)
        #expect(!"\(question.title) \(question.message)".contains("hunter2"))
        await fixture.model.confirm(question)
        #expect(fixture.copied.count == 1)
        #expect(fixture.copied.first?.text.contains("hunter2") == true && fixture.copied.first?.isSecret == true)
    }

    @Test func aConnectionWithoutPasswordHasNothingToLeaveOut() async throws {
        let fixture = try await Fixture([makeConnection("Shop", password: nil)])
        #expect(fixture.repository.all.first?.hasSecrets == false)
        fixture.model.copyConnectionString(try fixture.id("Shop"))
        #expect(fixture.model.notice == "Connection string copied")
    }

    // MARK: Paste (CON-1)

    @Test func pastingOpensTheFormFilledIn() async throws {
        let fixture = try await fixture()
        fixture.clipboard = "export DATABASE_URL='postgres://ada:pw@db.example.com/shop'\n"
        #expect(fixture.model.handlePasteShortcut(isEditingText: false))
        let form = try #require(fixture.model.form)
        #expect(form.isNew && form.fields.server.host == "db.example.com")
        fixture.model.form?.cancel()
        // Also while the user searches, because nobody looks for a whole connection string.
        #expect(fixture.model.handlePasteShortcut(isEditingText: true))
        #expect(fixture.model.form?.fields.server.host == "db.example.com")
    }

    @Test func otherTextGoesToTheSearchField() async throws {
        let fixture = try await fixture()
        for text in ["zeta", "https://example.com", nil] {
            fixture.clipboard = text
            #expect(!fixture.model.handlePasteShortcut(isEditingText: true))
        }
        fixture.clipboard = "zeta"
        #expect(fixture.model.handlePasteShortcut(isEditingText: false))
        #expect(fixture.model.form == nil && fixture.model.notice?.contains("no connection string") == true)
        fixture.clipboard = "postgres://db:99999"
        #expect(fixture.model.handlePasteShortcut(isEditingText: false))
        guard case .failed = fixture.model.form?.paste else { Issue.record("the form should explain the problem"); return }
    }

    @Test func theButtonAlwaysOpensTheForm() async throws {
        let fixture = try await Fixture()
        fixture.model.pasteConnectionString()
        guard case .failed = fixture.model.form?.paste else { Issue.record("the form should explain the problem"); return }
    }

    @Test func anOpenFormIsNeverReplaced() async throws {
        let fixture = try await fixture()
        let form = try fixture.form(editing: "Zeta")
        fixture.model.newConnection()
        fixture.model.edit(try fixture.id("Loose"))
        #expect(fixture.model.form === form)
    }

    // MARK: Loading

    @Test func aVaultThatCannotBeReadCanBeTriedAgain() async throws {
        let fixture = try await Fixture()
        fixture.vault.error.withLock { $0 = .accessDenied }
        await fixture.model.load()
        #expect(fixture.repository.state == .failed(.accessDenied))
        fixture.vault.error.withLock { $0 = nil }
        await fixture.model.load()
        #expect(fixture.repository.state == .loaded && fixture.model.sections.isEmpty)
    }

    @Test func addressesTellConnectionsApart() {
        #expect(makeConnection("a").address == "db.example.com / shop")
        #expect(makeConnection("a", port: 6432, database: nil).address == "db.example.com:6432")
        #expect(makeConnection("a", engine: .redis, database: "2").address == "db.example.com, database 2")
        var replicas = makeConnection("a", engine: .mongodb, host: "one")
        replicas.hosts.append(HostPort(host: "two", port: 27017))
        #expect(replicas.address == "one and 1 more / shop")
    }
}
