import DBCore
import DBStore
import Foundation
import Testing
@testable import DBConnectionsUI

@MainActor @Suite
struct FormModelTests {
    private let secret = "p@ss/word"
    private let string = "postgres://ada:p%40ss%2Fword@db.shop-prod.example.com:6432/shop?sslmode=require&application_name=web"

    // MARK: Connection strings (CON-1, CON-3)

    @Test func pastingFillsInEverythingAndForgetsTheText() async throws {
        let form = try await Fixture().form()
        form.editPasteText(string)
        #expect(form.paste == .applied(notes: []))
        #expect(form.pasteText.isEmpty)
        let server = form.fields.server
        #expect(server.kind == .postgres && server.host == "db.shop-prod.example.com" && server.port == "6432")
        #expect(server.login.username == "ada" && server.login.password == secret && server.database == "shop")
        #expect(server.tlsMode == .require)
        #expect(server.parameters.map(\.key) == ["application_name"])
        #expect(form.fields.name == "shop production")
        #expect(form.fields.effectiveEnvironment == .production)
        #expect(form.visibleSecrets.isEmpty)
        #expect(form.focusRequest == .name)
    }

    @Test func typingFillsInLiveAndKeepsTheText() async throws {
        let form = try await Fixture().form()
        var typed = ""
        for character in "redis://:pw@cache:6380/2" {
            typed.append(character)
            form.editPasteText(typed)
            #expect(form.pasteText == typed)
            #expect(form.paste == .none)
        }
        #expect(form.fields.server.kind == .redis && form.fields.server.host == "cache" && form.fields.server.port == "6380")
        form.finishPasteText()
        #expect(form.pasteText.isEmpty)
        #expect(form.fields.server.database == "2" && form.fields.server.login.password == "pw")
    }

    @Test func theNotesOfTheParserAreShown() async throws {
        let form = try await Fixture().form()
        form.read("mysql://root:pa@ss@10.0.0.4/app")
        guard case .applied(let notes) = form.paste else { Issue.record("not applied"); return }
        #expect(notes.contains { $0.contains("It is set to Development") })
        #expect(form.fields.effectiveEnvironment == .development)
    }

    @Test func aBrokenStringIsHiddenAndExplained() async throws {
        let form = try await Fixture().form()
        form.read("postgres://ada:hunter2@db:99999/shop")
        guard case .failed(let reason) = form.paste else { Issue.record("it should fail"); return }
        #expect(reason.contains("port"))
        #expect(!reason.contains("hunter2"))
        #expect(!form.isPasteTextVisible)
        #expect(form.pasteText.contains("hunter2"))
        #expect(form.focusRequest == .connectionString)
        #expect(form.fields == ConnectionFields())
        // The user can empty it and start again in plain sight.
        form.editPasteText("")
        #expect(form.paste == .none && form.isPasteTextVisible)
    }

    @Test func textThatIsNotAConnectionStringIsNotKept() async throws {
        let form = try await Fixture().form()
        form.read("correct horse battery staple")
        guard case .failed = form.paste else { Issue.record("it should fail"); return }
        #expect(form.pasteText.isEmpty)
        form.read(String(repeating: "x://", count: 100_000))
        guard case .failed = form.paste else { Issue.record("it should fail"); return }
        #expect(form.pasteText.isEmpty)
    }

    @Test func pastingAgainKeepsWhatTheUserDecided() async throws {
        let form = try await Fixture().form()
        form.read("postgres://a@one.example.com/first")
        #expect(form.fields.name == "first")
        form.fields.environment = .production
        form.fields.agentAccess = .off
        form.fields.server.usesSSH = true
        form.fields.server.sshHost = "bastion"
        form.read("postgres://a@two.example.com/second")
        #expect(form.fields.name == "second")
        #expect(form.fields.effectiveEnvironment == .production)
        #expect(form.paste == .applied(notes: []))
        #expect(form.fields.agentAccess == .off && form.fields.server.sshHost == "bastion" && form.fields.server.usesSSH)
        form.fields.name = "Mine"
        form.read("postgres://a@two.example.com/third")
        #expect(form.fields.name == "Mine")
    }

    @Test func productionTurnsOnTheSafeModeThatWasOff() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        let form = try fixture.form(editing: "Shop")
        #expect(form.fields.effectiveSafeMode == .off)
        form.fields.choose(.staging)
        #expect(form.fields.effectiveSafeMode == .off)
        form.fields.choose(.production)
        #expect(form.fields.effectiveSafeMode == .confirmWrites)
        // The user has the last word, also after a click in the environment that it already has.
        form.fields.safeMode = .off
        form.fields.choose(.production)
        await form.save().value
        #expect(fixture.repository.all.first?.safeMode == .off && fixture.repository.all.first?.environment == .production)
    }

    @Test func productionKeepsAStricterSafeMode() async throws {
        let form = try await Fixture().form()
        form.fields.safeMode = .readOnly
        form.fields.choose(.production)
        #expect(form.fields.effectiveSafeMode == .readOnly)
    }

    @Test func aNewConnectionFollowsTheEnvironmentUntilTheUserPicksASafeMode() async throws {
        let fixture = try await Fixture(), form = try fixture.form()
        form.read(string)
        #expect(form.fields.effectiveEnvironment == .production && form.fields.effectiveSafeMode == .confirmWrites)
        form.fields.choose(.staging)
        #expect(form.fields.effectiveSafeMode == .off)
        form.fields.choose(.production)
        await form.save().value
        #expect(fixture.repository.all.first?.safeMode == .confirmWrites)
    }

    @Test func aSavedProductionConnectionWithoutSafeModeStaysAsItIs() async throws {
        let form = try await Fixture([makeConnection("Shop", environment: .production)]).form(editing: "Shop")
        #expect(form.fields.effectiveSafeMode == .off)
    }

    @Test func pastingOverASavedConnectionKeepsItsIdentity() async throws {
        let fixture = try await Fixture([makeConnection("Shop", environment: .production, group: "Work")])
        let form = try fixture.form(editing: "Shop")
        form.read("mysql://root:new@db2.example.com/shop2")
        await form.save().value
        let saved = try #require(fixture.repository.all.first)
        #expect(fixture.repository.all.count == 1)
        #expect(saved.name == "Shop" && saved.alias == "shop" && saved.group == "Work" && saved.environment == .production)
        #expect(saved.engine == .mysql && saved.primaryHost?.host == "db2.example.com" && saved.password == "new")
    }

    @Test func aStringPastedInTheHostFieldFillsInTheForm() async throws {
        let form = try await Fixture().form()
        form.editHost(string)
        #expect(form.fields.server.host == "db.shop-prod.example.com" && form.fields.server.login.password == secret)
        form.editHost("other.example.com:7000")
        #expect(form.fields.server.host == "other.example.com" && form.fields.server.port == "7000")
        for typed in [":", ":7", ":70"] { form.editHost("other.example.com" + typed) }
        #expect(form.fields.server.host == "other.example.com:70", "typing must not move the port away")
    }

    @Test func theShortcutOnlyTakesConnectionStrings() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        for text in ["ada", "db:5432", "https://example.com", nil] {
            fixture.clipboard = text
            #expect(!form.handlePasteShortcut(in: .username, isEditingText: true))
        }
        #expect(form.fields == ConnectionFields())
        // Nobody wants a whole connection string, with its password, in the field of the name.
        for (field, host) in [(FormField.name, "db1"), (.host, "db2"), (.connectionString, "db3")] {
            fixture.clipboard = "postgres://ada:pw@\(host)/shop"
            #expect(form.handlePasteShortcut(in: field, isEditingText: true))
            #expect(form.fields.server.host == host && form.fields.name == "shop")
        }
        fixture.clipboard = "db4:5432"
        #expect(form.handlePasteShortcut(in: nil, isEditingText: false))
        #expect(form.fields.server.host == "db4")
        fixture.clipboard = "nothing"
        #expect(!form.handlePasteShortcut(in: nil, isEditingText: false))
        #expect(form.handlePasteShortcut(in: .connectionString, isEditingText: true))
        guard case .failed = form.paste else { Issue.record("it should explain the problem"); return }
    }

    // MARK: Validation

    @Test func problemsAppearWhenTheUserTriesToSave() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.fields.alias = "Not valid"
        #expect(form.problems.isEmpty)
        await form.save().value
        #expect(Set(form.problems.keys) == [.host, .alias])
        #expect(form.focusRequest == .host)
        #expect(fixture.repository.all.isEmpty && fixture.model.form != nil)
        form.fields.server.host = "db"
        #expect(Set(form.problems.keys) == [.alias])
        form.runTest()
        #expect(form.testState == .idle && form.focusRequest == .alias)
        #expect(fixture.sessions.opened.isEmpty)
    }

    @Test func aProblemIsNeverHidden() async throws {
        let form = try await Fixture().form()
        form.fields.server.host = "db"
        form.fields.alias = "Not valid"
        form.fields.agentAccess = .off
        await form.save().value
        #expect(form.problems[.alias] != nil && form.focusRequest == .alias)
    }

    @Test func theAliasOfAnotherConnectionIsRefused() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        let form = try fixture.form()
        form.fields.server.host = "db"
        form.fields.alias = "shop"
        await form.save().value
        #expect(form.problems[.alias]?.contains("already") == true)
        form.fields.alias = ""
        form.fields.name = "Shop"
        #expect(form.effectiveAlias == "shop-2")
        await form.save().value
        #expect(fixture.repository.all.map(\.alias).sorted() == ["shop", "shop-2"])
    }

    // MARK: Test (CON-6)

    @Test func aGoodTestShowsTheServer() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        fixture.sessions.set { $0.info = ServerInfo(product: "CockroachDB", version: "v25\u{202E}.1\n") }
        form.runTest()
        #expect(form.testState == .running)
        await wait(for: "the test") { form.testState != .running }
        guard case .succeeded(let report) = form.testState else { Issue.record("\(form.testState)"); return }
        #expect(report.product == "CockroachDB" && report.version == "v25 .1")
        #expect(report.latency < .seconds(1))
        #expect(fixture.sessions.opened.first?.password == secret)
        #expect(fixture.sessions.purposes == [.interactive(readOnly: false), .agent(readOnly: true)])
        await wait(for: "the sessions to close") { fixture.sessions.closedCount == 2 }
        #expect(fixture.repository.all.isEmpty, "a test saves nothing")
    }

    @Test func aFailedTestShowsTheErrorOfTheServer() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        fixture.sessions.set { $0.openError = .server(ServerError(message: "no such database", code: "3D000", detail: "detail", hint: "create it")) }
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        guard case .failed(let failure) = form.testState else { Issue.record("\(form.testState)"); return }
        #expect(failure.message == "no such database (3D000)" && failure.detail == "detail\nHint: create it")

        fixture.sessions.set { $0.openError = nil; $0.pingError = .connection("The server closed the connection.") }
        form.runTest()
        await wait(for: "the second test") { form.testState != .running }
        guard case .failed(let failure) = form.testState else { Issue.record("\(form.testState)"); return }
        #expect(failure.message == "The server closed the connection." && failure.detail == nil)
        await wait(for: "the session to close") { fixture.sessions.closedCount == 1 }
    }

    @Test func aHugeErrorIsCut() {
        let failure = FailureText(DBError.server(ServerError(message: String(repeating: "x\u{0}", count: 1_000_000), detail: String(repeating: "y", count: 1_000_000))))
        #expect(failure.message.count <= 1001 && failure.message.hasSuffix("…"))
        #expect((failure.detail?.count ?? 0) <= 1001)
        #expect(FailureText(DBError.connection(" \n")).message == "The server gave no reason.")
    }

    @Test func aTestThatHangsCanBeStoppedAndItsAnswerIsIgnored() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        fixture.sessions.set { $0.isStuck = true }
        form.runTest()
        await wait(for: "the session") { fixture.sessions.opened.count == 1 }
        form.cancelTest()
        #expect(form.testState == .idle)
        fixture.sessions.set { $0.isStuck = false }
        await wait(for: "the late session to close") { fixture.sessions.closedCount == 1 }
        #expect(form.testState == .idle)
    }

    @Test func theResultGoesAwayWhenTheServerChanges() async throws {
        let form = try await Fixture().form()
        form.read(string)
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        form.fields.name = "Other name"
        form.fields.color = .red
        #expect(form.testState != .idle)
        form.fields.server.login.password = "other"
        #expect(form.testState == .idle)
    }

    @Test func aReadOnlyConnectionIsTestedAsReadOnly() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        form.fields.safeMode = .readOnly
        form.runTest()
        await wait(for: "the test") { form.testState != .running }
        #expect(fixture.sessions.purposes == [.interactive(readOnly: true), .agent(readOnly: true)])
    }

    @Test func latencyIsReadable() {
        func text(_ latency: Duration) -> String { ServerReport(product: "", version: "", latency: latency).latencyText }
        #expect(text(.microseconds(300)) == "less than 1 ms")
        #expect(text(.milliseconds(12)) == "12 ms")
        #expect(text(.milliseconds(2500)) == "\(2.5.formatted(.number.precision(.fractionLength(1)))) s")
    }

    // MARK: Save

    @Test func savingANewConnectionSelectsIt() async throws {
        let fixture = try await Fixture([makeConnection("Aaa")])
        fixture.model.searchText = "aaa"
        let form = try fixture.form()
        form.read(string)
        await form.save().value
        #expect(fixture.model.form == nil)
        #expect(fixture.model.searchText.isEmpty)
        #expect(fixture.model.selection == (try fixture.id("shop production")))
        #expect(fixture.opened.isEmpty && fixture.authorizations.isEmpty)
    }

    @Test func saveAndOpen() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        form.save(opens: true)
        await form.save(opens: true).value
        await wait(for: "the save") { fixture.model.form == nil }
        #expect(fixture.repository.all.count == 1, "a double click saves once")
        #expect(fixture.opened == ["shop production"])
    }

    @Test func givingAgentsMoreAccessNeedsConfirmation() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .off)])
        let form = try fixture.form(editing: "Shop")
        #expect(!form.raisesAgentAccess)
        form.fields.agentAccess = .readOnly
        #expect(form.raisesAgentAccess)
        fixture.confirms = false
        await form.save().value
        #expect(fixture.authorizations.map(\.current) == [.off])
        #expect(form.saveFailure?.message.contains("not confirmed") == true)
        #expect(!form.isSaving && fixture.model.form === form)
        #expect(fixture.repository.all.first?.agentAccess == .off)
        fixture.confirms = true
        await form.save().value
        #expect(fixture.repository.all.first?.agentAccess == .readOnly && fixture.model.form == nil)
    }

    /// What the approval window suggests (APR-9).
    @Test func theDurationIsSavedAndALongerOneIsConfirmed() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .readOnly)]), form = try fixture.form(editing: "Shop")
        #expect(form.hasDuration && !form.raisesDuration && form.fields.approvalDuration == nil)
        form.fields.approvalDuration = .minutes30
        #expect(form.raisesDuration)
        await form.save().value
        #expect(fixture.repository.all.first?.approvalDuration == .minutes30 && fixture.authorizations.map(\.parts) == [[.duration]])
        let again = try fixture.form(editing: "Shop")
        #expect(again.fields.approvalDuration == .minutes30 && !again.raisesDuration)
        // Nothing asks then, so the form does not show it, and what it hides does not change.
        again.fields.approvalDuration = .untilQuit
        again.agentAccess = AgentAccess(read: .allow)
        #expect(!again.hasDuration)
        await again.save().value
        #expect(fixture.repository.all.first?.approvalDuration == .minutes30 && fixture.authorizations.last?.parts == [.access])
    }

    @Test func theDefaultDurationComesFromTheSettings() async throws {
        let fixture = try await Fixture([makeConnection("Shop", access: .readOnly)], standardDuration: .minutes30), form = try fixture.form(editing: "Shop")
        #expect(form.duration == .minutes30 && !form.raisesDuration)
        form.fields.approvalDuration = .once
        #expect(form.duration == .once && !form.raisesDuration)
        await form.save().value
        #expect(fixture.repository.all.first?.approvalDuration == .once && fixture.authorizations.isEmpty)
        let again = try fixture.form(editing: "Shop")
        again.fields.approvalDuration = nil
        #expect(again.raisesDuration)
        await again.save().value
        #expect(fixture.repository.all.first?.approvalDuration == nil && fixture.authorizations.map(\.parts) == [[.duration]])
    }

    @Test func aNewConnectionAboveReadOnlyNeedsConfirmationToo() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        #expect(!form.raisesAgentAccess)
        form.fields.agentAccess = .readWrite
        #expect(form.raisesAgentAccess)
        fixture.confirms = false
        await form.save().value
        #expect(fixture.repository.all.isEmpty && form.saveFailure != nil)
    }

    @Test func aVaultThatFailsKeepsTheForm() async throws {
        let fixture = try await Fixture()
        let form = try fixture.form()
        form.read(string)
        fixture.vault.error.withLock { $0 = .accessDenied }
        await form.save().value
        #expect(form.saveFailure?.message == VaultError.accessDenied.localizedDescription)
        #expect(form.fields.server.login.password == secret && fixture.model.form === form)
    }

    @Test func theFocusStartsWhereTheWorkIs() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        #expect(try fixture.form().focusRequest == .connectionString)
        fixture.model.form?.cancel()
        #expect(try fixture.form(editing: "Shop").focusRequest == .name)
    }

    @Test func cancellingSavesNothing() async throws {
        let fixture = try await Fixture([makeConnection("Shop")])
        let form = try fixture.form(editing: "Shop")
        form.fields.name = "Changed"
        form.cancel()
        #expect(fixture.model.form == nil && fixture.repository.all.map(\.name) == ["Shop"])
    }
}
