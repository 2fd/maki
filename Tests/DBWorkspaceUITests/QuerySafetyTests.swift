import DBCore
import DBDesign
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// The rules of the connection (QRY-5), and what is not lost by accident.
@MainActor
struct QuerySafetyTests {
    private func fixture(_ safeMode: SafeMode, engine: Engine = .postgres) throws -> Fixture {
        try Fixture(FakeServer([.users(), .users(3, name: "orders")], others: ["analytics": []]), engine: engine, safeMode: safeMode)
    }

    /// Asks to run everything and waits for the question.
    private func ask(_ fixture: Fixture, _ text: String) async throws -> (QueryTabModel, RunConfirmation) {
        let query = try await fixture.query(text)
        query.runAll()
        try await until { query.confirmation != nil || query.phase == .idle }
        return (query, try #require(query.confirmation))
    }

    // MARK: Read-only

    @Test func readOnlyRefusesWithoutAskingTheServer() async throws {
        let fixture = try fixture(.readOnly)
        let query = try await fixture.query("SELECT 1;\nDELETE FROM users WHERE id = 1")
        try await fixture.run(query)
        #expect(fixture.server.calls(.execute) == 0)
        #expect(query.results.isEmpty)
        let refusal = try #require(query.refusal)
        #expect(refusal.message == "This connection is read-only.")
        #expect(refusal.detail?.contains("DELETE FROM users") == true)
        #expect(query.marker?.offset == 10)
        await settle()
        #expect(try await fixture.history.page().entries.isEmpty)
        query.dismissRefusal()
        #expect(query.refusal == nil)
    }

    @Test func aReadOnlyConnectionOpensAReadOnlySession() async throws {
        let fixture = try fixture(.readOnly)
        let query = try await fixture.query("SELECT 1; SELECT * FROM users")
        try await fixture.run(query)
        // One by one: a read-only session does not take several at once.
        #expect(query.results.map(\.outcome) == [.finished, .finished])
        #expect(fixture.server.executed.map(\.text) == ["SELECT 1", "SELECT * FROM users"])
        #expect(fixture.server.purposes == [.interactive(readOnly: true), .interactive(readOnly: true)])
    }

    @Test(arguments: [Engine.redis, .memcached, .mongodb]) func readOnlyAppliesToEveryEngine(_ engine: Engine) async throws {
        let fixture = try fixture(.readOnly, engine: engine)
        let writes: [Engine: String] = [.redis: "SET a 1", .memcached: "delete a", .mongodb: "db.users.deleteOne({_id: 1})"]
        let query = try await fixture.query(try #require(writes[engine]))
        try await fixture.run(query)
        #expect(query.refusal != nil)
        #expect(fixture.server.calls(.execute) == 0)
    }

    @Test func onlyWhereTheServerHelpsItIsSaid() {
        for engine in Engine.allCases {
            let text = SafeMode.readOnlyExplanation(for: engine)
            let isEnforced = [.postgres, .mysql].contains(engine)
            #expect(text.contains("The server refuses changes too") == isEnforced)
            // Of a file and of a service, only the session knows it.
            #expect(text.contains("no read-only mode") == (!isEnforced && engine.hasServers))
        }
        // This app cannot log in to Memcached with a user.
        #expect(!SafeMode.readOnlyExplanation(for: .memcached).contains("user"))
    }

    @Test(arguments: [SafeMode.readOnly, .confirmWrites, .off]) func aMistakeInTheTextIsShownInsteadOfTheRules(_ mode: SafeMode) async throws {
        let fixture = try fixture(mode, engine: .redis)
        let query = try await fixture.query("GET a\nSET b \"open")
        try await fixture.run(query)
        #expect(query.confirmation == nil)
        #expect(fixture.server.calls(.execute) == 0)
        let refusal = try #require(query.refusal)
        #expect(!refusal.message.contains("read-only"))
        #expect(query.marker?.message == refusal.message)
        #expect((6...17).contains(query.marker?.offset ?? 0))
    }

    // MARK: Questions

    @Test func confirmWritesAsksAndRunsExactlyThat() async throws {
        let fixture = try fixture(.confirmWrites)
        let (query, question) = try await ask(fixture, "SELECT 1; UPDATE users SET role = 'x' WHERE id = 1")
        #expect(question.title == "Run 2 statements?")
        #expect(question.text.revealed.text == "UPDATE users SET role = 'x' WHERE id = 1")
        #expect(question.selectionNote == "One of them needs your confirmation:")
        #expect(question.reasons == ["This connection asks before every write."])
        #expect(question.database == "shop")
        #expect(fixture.server.calls(.execute) == 0)
        for command in [WorkspaceCommand.run, .runAll, .closeTab, .newQuery] { #expect(!fixture.workspace.canPerform(command)) }
        query.confirm()
        try await query.settled()
        #expect(fixture.server.executed.map(\.text) == ["SELECT 1", "UPDATE users SET role = 'x' WHERE id = 1"])
        #expect(query.confirmation == nil)
    }

    @Test func sayingNoRunsNothing() async throws {
        let fixture = try fixture(.confirmWrites)
        let (query, _) = try await ask(fixture, "UPDATE users SET role = 'x' WHERE id = 1")
        query.cancelConfirmation()
        query.confirm()
        await settle()
        #expect(fixture.server.calls(.execute) == 0)
        #expect(fixture.workspace.canPerform(.runAll))
    }

    @Test(arguments: SafeMode.allCases, ["DROP TABLE users", "TRUNCATE users", "DELETE FROM users", "UPDATE users SET role = 'x'"])
    func destructiveStatementsNeverRunAtOnce(_ mode: SafeMode, _ text: String) async throws {
        let fixture = try fixture(mode)
        let query = try await fixture.query(text)
        query.runAll()
        try await until { query.phase == .idle }
        #expect(mode == .readOnly ? query.refusal != nil : query.confirmation != nil)
        #expect(fixture.server.calls(.execute) == 0)
    }

    @Test func withoutSafeModeAPlainWriteRuns() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("UPDATE users SET role = 'x' WHERE id = 1")
        try await fixture.run(query)
        #expect(query.selectedResult?.summary == "3 rows changed")
    }

    @Test func aRuleThatChangesMeanwhileCounts() async throws {
        let fixture = try fixture(.confirmWrites)
        let (query, _) = try await ask(fixture, "UPDATE users SET role = 'x' WHERE id = 1")
        var connection = fixture.workspace.connection
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        #expect(query.confirmation == nil)
        query.runAll()
        try await until { query.phase == .idle }
        #expect(query.refusal != nil)
        #expect(fixture.server.calls(.execute) == 0)
    }

    @Test func aSessionThatIsOpenBecomesReadOnly() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("SELECT 1")
        try await fixture.run(query)
        var connection = fixture.workspace.connection
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        try await fixture.run(query)
        #expect(fixture.server.purposes.last == .interactive(readOnly: true))
        #expect(query.selectedResult?.outcome == .finished)
    }

    // MARK: Work that would be lost

    @Test func closingARunningQueryAsks() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("SELECT 1")
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        #expect(fixture.workspace.runningQueryCount == 1)
        #expect(fixture.workspace.closingQuestion == .init(title: "Close the window?", message: "A query is still running and will be stopped.", action: "Close window"))
        fixture.workspace.perform(.closeTab)
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Close “Query 1”?" && prompt.discardTitle == "Stop and close")
        #expect(prompt.save == nil)
        fixture.workspace.context.prompt = nil
        #expect(fixture.workspace.tabs.count == 1)
        fixture.settings.confirmsStoppingQueries = false
        #expect(fixture.workspace.closingQuestion == nil)
        fixture.workspace.perform(.closeTab)
        #expect(fixture.workspace.tabs.isEmpty)
        gate.open()
    }

    @Test func closingWithAnOpenTransactionAsks() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("BEGIN; UPDATE users SET role = 'x' WHERE id = 1")
        try await fixture.run(query)
        #expect(query.hasOpenTransaction)
        fixture.workspace.perform(.closeTab)
        #expect(fixture.workspace.context.prompt?.message == "A transaction is open and will be rolled back.")
        fixture.workspace.context.prompt = nil
        query.text = "COMMIT"
        try await fixture.run(query)
        #expect(!query.hasOpenTransaction)
        #expect(query.interruption == nil)
    }

    @Test func aTransactionEndsWithItsSession() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("BEGIN")
        try await fixture.run(query)
        fixture.server.fail(.execute, .connection("The connection dropped and the server rolled back the open transaction."))
        query.text = "SELECT 1"
        try await fixture.run(query)
        #expect(!query.hasOpenTransaction)
    }

    @Test(arguments: [
        ("BEGIN", TransactionStep.begins), ("begin work", .begins), ("/* a */ START TRANSACTION READ ONLY", .begins), ("COMMIT", .ends), ("ROLLBACK", .ends), ("END", .ends),
        ("ROLLBACK TO SAVEPOINT a", nil), ("rollback work to a", nil), ("COMMIT AND CHAIN", nil), ("COMMIT AND NO CHAIN", .ends), ("COMMIT PREPARED 'x'", nil), ("SELECT 'BEGIN'", nil), ("", nil),
    ] as [(String, TransactionStep?)])
    func followsTransactions(_ text: String, _ expected: TransactionStep?) {
        #expect(TransactionStep(text, language: .sql(.postgres)) == expected)
        #expect(TransactionStep(text, language: .redis) == nil)
    }

    // MARK: Editing the connection

    private func update(_ fixture: Fixture, _ change: (inout ConnectionConfig) -> Void) {
        var connection = fixture.workspace.connection
        change(&connection)
        fixture.workspace.update(connection)
    }

    private static let edits: [@Sendable (inout ConnectionConfig) -> Void] = [{ $0.safeMode = .readOnly }, { $0.username = "other" }, { $0.hosts = [HostPort(host: "eu.example.com", port: 5432)] }]

    @Test(arguments: [0, 1, 2]) func anOpenTransactionIsNotRolledBackWithoutAsking(_ edit: Int) async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("BEGIN; UPDATE users SET role = 'x' WHERE id = 1")
        try await fixture.run(query)
        let session = query.link.sessionNumber
        update(fixture, Self.edits[edit])
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Disconnect “Query 1”?")
        #expect(prompt.message.hasSuffix("A transaction is open and will be rolled back."))
        #expect(prompt.discardTitle == "Roll back and reconnect")
        // Nobody answered yet.
        #expect(await query.link.isOpen(sessionNumber: session) && query.hasOpenTransaction)
        prompt.discard()
        #expect(!query.hasOpenTransaction && !query.waitsForSettings)
        #expect(query.link.status == .disconnected)
    }

    @Test func sayingNoKeepsTheTransactionUntilItsEnd() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("BEGIN; UPDATE users SET role = 'x' WHERE id = 1")
        try await fixture.run(query)
        update(fixture) { $0.safeMode = .readOnly }
        fixture.workspace.context.prompt = nil
        #expect(query.waitsForSettings && query.hasOpenTransaction)
        // Another edit does not ask again.
        update(fixture) { $0.name = "Shop EU" }
        #expect(fixture.workspace.context.prompt == nil && query.waitsForSettings)
        // The new rules apply at once, except for the end of what was already done.
        query.text = "DELETE FROM users WHERE id = 2"
        try await fixture.run(query)
        #expect(query.refusal?.message == "This connection is read-only.")
        query.text = "COMMIT"
        query.runAll()
        try await until { query.confirmation != nil }
        query.confirm()
        try await query.settled()
        #expect(fixture.server.executed.last?.text == "COMMIT")
        #expect(!query.waitsForSettings && !query.hasOpenTransaction)
        // And then the session is a read-only one.
        query.text = "SELECT 1"
        try await fixture.run(query)
        #expect(fixture.server.purposes.last == .interactive(readOnly: true))
        query.text = "COMMIT"
        try await fixture.run(query)
        #expect(query.refusal != nil && query.confirmation == nil)
    }

    @Test func aRunningStatementIsNotBrokenWithoutAsking() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("DELETE FROM users WHERE id = 1")
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        update(fixture) { $0.hosts = [HostPort(host: "eu.example.com", port: 5432)] }
        #expect(fixture.workspace.context.prompt?.discardTitle == "Stop and reconnect")
        fixture.workspace.context.prompt = nil
        gate.open()
        try await query.settled()
        #expect(query.selectedResult?.outcome == .finished)
        // The window stays in the old place, and its queries too.
        #expect(fixture.workspace.connection.primaryHost?.host == "db.example.com")
    }

    @Test func anEditThatKeepsTheSessionDoesNotAsk() async throws {
        let fixture = try fixture(.off)
        let query = try await fixture.query("BEGIN")
        try await fixture.run(query)
        update(fixture) { ($0.name, $0.safeMode) = ("Shop EU", .confirmWrites) }
        #expect(fixture.workspace.context.prompt == nil)
        #expect(query.hasOpenTransaction && !query.waitsForSettings)
        fixture.settings.confirmsStoppingQueries = false
        update(fixture) { $0.password = "rotated" }
        #expect(fixture.workspace.context.prompt == nil && !query.hasOpenTransaction)
    }

    @Test func aSaveInTheServerEndsBeforeItsSession() async throws {
        let fixture = try fixture(.off)
        let table = try await fixture.open("orders")
        fixture.edit { table.addRow() }
        let review = try await fixture.review(table)
        let gate = fixture.server.hold(.apply)
        review.save()
        try await until { fixture.server.calls(.apply) == 1 }
        update(fixture) { $0.password = "rotated" }
        #expect(fixture.workspace.link.status != .disconnected)
        let session = try #require(fixture.server.state.withLock { $0.sessions.first })
        await settle()
        #expect(await session.isAlive)
        gate.open()
        try await until { table.review == nil && !table.isLoading }
        #expect(fixture.server.applied.count == 1 && table.failure == nil)
        #expect(await session.isClosedSoon)
        #expect(fixture.server.calls(.open) == 2)
    }

    @Test func closingEverythingAsksOnceForChangesAndQueries() async throws {
        let fixture = try fixture(.off)
        let table = try await fixture.open("orders")
        fixture.edit { table.addRow() }
        let query = try await fixture.query("BEGIN")
        try await fixture.run(query)
        fixture.workspace.closeTabs(Set(fixture.workspace.tabs.map(\.id)))
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Discard 1 change?")
        #expect(prompt.message == "Closing the tab discards what is not saved.\nA transaction is open and will be rolled back.")
        prompt.discard()
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func changingTheDatabaseKeepsTheQueries() async throws {
        let fixture = try fixture(.off)
        try await fixture.open("orders")
        let query = try await fixture.query("SELECT 1")
        fixture.workspace.useDatabase("analytics")
        #expect(fixture.workspace.context.prompt == nil)
        #expect(fixture.workspace.tabs.map(\.model.title) == ["Query 1"])
        #expect(query.text == "SELECT 1")
    }
}
