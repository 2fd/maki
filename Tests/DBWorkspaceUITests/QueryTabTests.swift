import DBCore
import DBDesign
import DBLanguage
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct QueryTabTests {
    private let tables = [FakeTable.users(), .users(3, name: "orders")]

    private func fixture(_ safeMode: SafeMode = .off, engine: Engine = .postgres, rowsPerPage: Int = 500) throws -> Fixture {
        try Fixture(FakeServer(tables, others: ["analytics": [.users(1, name: "events")]]), engine: engine, safeMode: safeMode, rowsPerPage: rowsPerPage)
    }

    // MARK: What runs

    @Test func runsTheStatementUnderTheCursor() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT * FROM users;\n\n-- the second\nSELECT * FROM orders;\n")
        query.selection = 30..<30
        fixture.workspace.perform(.run)
        try await query.settled()
        #expect(fixture.server.executed == [Executed(text: "-- the second\nSELECT * FROM orders", limit: 500, database: "shop")])
        let result = try #require(query.selectedResult)
        #expect(result.outcome == .finished && result.set.rows.count == 3)
        #expect(result.title == "SELECT orders")
        #expect(result.summary == "3 rows")
    }

    @Test func runsOnlyTheSelection() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1 FROM users WHERE id = 1")
        query.selection = 0..<8
        query.run()
        try await query.settled()
        #expect(fixture.server.executed.map(\.text) == ["SELECT 1"])
    }

    @Test func theStatementUnderTheCursorEndsWhereItsDelimiterSays() async throws {
        let fixture = try fixture(engine: .mysql)
        let trigger = "CREATE TRIGGER t BEFORE INSERT ON users FOR EACH ROW IF NEW.role = '' THEN SET NEW.role = 'x'; END IF"
        let text = "SELECT 1;\nDELIMITER //\n\(trigger)//\nCALL a(); CALL b()//\nDELIMITER ;\nSELECT 2; SELECT 3"
        let query = try await fixture.query(text)
        func run(_ selected: Range<Int>) async throws -> [String] {
            let before = fixture.server.executed.count
            query.selection = selected
            query.run()
            try await query.settled()
            return fixture.server.executed.dropFirst(before).map(\.text)
        }
        func range(_ part: String) -> Range<Int> { Range((text as NSString).range(of: part))! }
        let cursor = range("SET NEW").lowerBound
        #expect(try await run(cursor..<cursor) == [trigger])
        // Also when it is selected, with its delimiter or not.
        #expect(try await run(range(trigger)) == [trigger])
        #expect(try await run(range("DELIMITER //\n\(trigger)//\n")) == [trigger])
        #expect(try await run(range("\(trigger)//\nCALL a(); CALL b()//")) == [trigger, "CALL a(); CALL b()"])
        #expect(try await run(range("SELECT 2; SELECT 3")) == ["SELECT 2", "SELECT 3"])
        // A piece from the inside is on its own.
        #expect(try await run(range("CALL a(); CALL")) == ["CALL a()", "CALL"])
        #expect(try await run(range("SELECT 2; SEL")) == ["SELECT 2", "SEL"])
    }

    @Test func aSelectionInsideOfACommentCanRun() {
        let text = "/* SELECT 1; SELECT 2 */ SELECT 3", language = QueryLanguage.sql(.postgres)
        #expect(QueryStatement.split(text, in: 3..<21, language: language) == [QueryStatement(text: "SELECT 1", offset: 3), QueryStatement(text: "SELECT 2", offset: 13)])
        #expect(QueryStatement.split(text, in: 0..<999, language: language).map(\.text) == [text])
        #expect(QueryStatement.split("", in: 0..<0, language: language) == [])
    }

    @Test func eachStatementHasItsResult() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT * FROM users; INSERT INTO orders (id) VALUES (9); SELECT 1")
        try await fixture.run(query)
        #expect(query.results.map(\.title) == ["SELECT users", "INSERT orders", "SELECT"])
        #expect(query.results.map(\.summary) == ["12 rows", "3 rows changed", "1 row"])
        #expect(query.results.map(\.set.duration) == [.milliseconds(23), .milliseconds(5), .milliseconds(2)])
        // The last one is in front, and the user can go around.
        #expect(query.selectedResultID == query.results[2].id)
        fixture.workspace.perform(.nextResult)
        #expect(query.selectedResultID == query.results[0].id)
        fixture.workspace.perform(.previousResult)
        #expect(query.selectedResultID == query.results[2].id)
    }

    @Test func aFailureStopsTheRunAndKeepsWhatCameBefore() async throws {
        let fixture = try fixture()
        let text = "SELECT * FROM users;\nSELECT *\nFROM nope;\nSELECT 1"
        let query = try await fixture.query(text)
        try await fixture.run(query)
        #expect(fixture.server.executed.count == 2)
        #expect(query.results.map(\.outcome) == [.finished, .failed(Failure("relation \"nope\" does not exist (42P01)", detail: "Hint: Check the name of the table.")), .skipped])
        #expect(query.selectedResultID == query.results[1].id)
        #expect(query.results[1].failedLine == 3)
        let position = (text as NSString).range(of: "nope").location
        #expect(query.marker == EditorMarker(offset: position, message: "relation \"nope\" does not exist (42P01)"))
        query.revealError()
        #expect(query.selection == position..<position)
        // The position means nothing in another text.
        query.text += " "
        #expect(query.marker == nil)
    }

    @Test func anErrorInATextThatChangedMeanwhileHasNoPosition() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT * FROM nope")
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        query.text = "-- a comment\n" + query.text
        gate.open()
        try await query.settled()
        #expect(query.marker == nil)
        #expect(query.selectedResult?.failedLine == nil)
        #expect(query.selectedResult?.outcome != .finished)
    }

    @Test func aStatementCanReturnSeveralResults() async throws {
        let fixture = try fixture(engine: .mysql)
        let rows = ResultSet(columns: [ResultColumn(name: "a")], rows: [[.int(1)]], duration: .milliseconds(1))
        fixture.server.answer("CALL report()", rows, rows, ResultSet(affectedRows: 0, commandTag: "OK", notices: ["Note 1: done"]))
        let query = try await fixture.query("CALL report()")
        try await fixture.run(query)
        #expect(query.results.map(\.title) == ["CALL", "CALL (2)"])
        #expect(query.results.last?.set.notices == ["Note 1: done"])
    }

    @Test func nothingToRunDoesNothing() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("  \n")
        #expect(!fixture.workspace.canPerform(.run) && !fixture.workspace.canPerform(.runAll))
        query.text = "-- only a comment"
        query.runAll()
        query.run()
        await settle()
        #expect(query.phase == .idle)
        #expect(fixture.server.calls(.execute) == 0)
    }

    // MARK: Sessions

    @Test func aLongQueryBlocksNeitherTablesNorOtherQueries() async throws {
        let fixture = try fixture()
        let slow = try await fixture.query("SELECT * FROM users")
        let gate = fixture.server.hold(.execute)
        slow.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        let other = try await fixture.query("SELECT * FROM orders")
        try await fixture.run(other)
        #expect(other.selectedResult?.outcome == .finished)
        let table = try await fixture.open("orders")
        #expect(table.content.rows.count == 3)
        #expect(slow.isRunning)
        gate.open()
        try await slow.settled()
        #expect(slow.selectedResult?.set.rows.count == 12)
        #expect(fixture.server.calls(.open) == 3)
    }

    @Test func aFailedConnectionIsNotInTheHistory() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1; SELECT 2")
        fixture.server.fail(.open, .connection("Connection refused."))
        try await fixture.run(query)
        #expect(query.results.map(\.outcome) == [.failed(Failure("Connection refused.")), .skipped])
        #expect(fixture.server.calls(.execute) == 0)
        await settle()
        #expect(try await fixture.history.page().entries.isEmpty)
        // The next run connects again.
        try await fixture.run(query)
        #expect(query.results.map(\.outcome) == [.finished, .finished])
    }

    @Test func aStatementThatMayHaveRunIsNeverRepeated() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("INSERT INTO users (id) VALUES (1)")
        fixture.server.fail(.execute, .outcomeUnknown("The connection dropped."))
        try await fixture.run(query)
        #expect(fixture.server.calls(.execute) == 1)
        guard case .failed(let failure)? = query.selectedResult?.outcome else { throw Failure("It did not fail.") }
        #expect(failure.isOutcomeUnknown)
        #expect(try await fixture.recorded().first?.status == .outcomeUnknown)
    }

    /// Runs a script, does something while its first statement is on the server, and lets it go on.
    private func interrupting(_ fixture: Fixture, _ change: (QueryTabModel) async throws -> Void) async throws -> QueryTabModel {
        let query = try await fixture.query("INSERT INTO orders (id) VALUES (8); INSERT INTO orders (id) VALUES (9); SELECT 1")
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        try await change(query)
        gate.open()
        try await query.settled()
        return query
    }

    @Test func aScriptNeverGoesOnInAnotherServer() async throws {
        let fixture = try fixture()
        let query = try await interrupting(fixture) { _ in
            var connection = fixture.workspace.connection
            connection.hosts = [HostPort(host: "eu.example.com", port: 5432)]
            fixture.workspace.update(connection)
            fixture.workspace.context.prompt?.discard()
        }
        #expect(fixture.server.executed.count == 1)
        #expect(query.results.map(\.outcome).last == .skipped)
        #expect(!query.results.dropFirst().contains { $0.outcome == .finished })
    }

    @Test func aScriptStopsWhenTheSessionDrops() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1; SELECT 2")
        fixture.server.dropsAfterExecuting()
        try await fixture.run(query)
        #expect(fixture.server.executed.map(\.text) == ["SELECT 1"])
        #expect(query.results[0].outcome == .finished)
        #expect(query.results[1].outcome != .finished)
    }

    @Test func aScriptStopsWhenTheRulesChange() async throws {
        let fixture = try fixture()
        let query = try await interrupting(fixture) { _ in
            var connection = fixture.workspace.connection
            connection.safeMode = .confirmWrites
            fixture.workspace.update(connection)
        }
        #expect(fixture.server.executed.count == 1)
        let reason = Failure("The connection dropped or was edited, so the run ended here. This statement was not sent.")
        #expect(query.results.map(\.outcome) == [.finished, .failed(reason), .skipped])
        #expect(try await fixture.recorded().count == 1)
    }

    @Test func useStaysInItsTabUntilTheWindowMoves() async throws {
        let fixture = try fixture(engine: .mysql)
        let query = try await fixture.query("USE analytics; SELECT 1")
        try await fixture.run(query)
        #expect(query.database == "analytics" && query.isInAnotherDatabase)
        #expect(fixture.workspace.link.database == "shop")
        #expect(fixture.server.executed.map(\.database) == ["shop", "analytics"])
        let untouched = try await fixture.query("SELECT 2")
        fixture.workspace.useDatabase("analytics")
        try await until { !fixture.workspace.isChangingDatabase && fixture.workspace.link.database == "analytics" }
        #expect(fixture.workspace.tabs.count == 2)
        try await fixture.run(untouched)
        #expect(fixture.server.executed.last?.database == "analytics")
        #expect(!query.isInAnotherDatabase)
    }

    // MARK: Stopping

    @Test func stopCancelsTheStatementAndTheRest() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1; SELECT 2; SELECT 3")
        fixture.server.hold(.execute).open()
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 2 }
        fixture.workspace.perform(.stop)
        #expect(query.phase == .stopping)
        gate.open()
        try await query.settled()
        #expect(query.results.map(\.outcome) == [.finished, .stopped, .skipped])
        #expect(fixture.server.cancelled == [.execute])
        #expect(try await fixture.recorded(2).map(\.status) == [.cancelled, .succeeded])
        #expect(!fixture.workspace.canPerform(.stop))
    }

    @Test func aSecondStopClosesTheSession() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1")
        let gate = fixture.server.hold(.execute)
        query.runAll()
        try await until { fixture.server.calls(.execute) == 1 }
        query.stop()
        query.stop()
        #expect(query.link.status == .disconnected)
        let session = try #require(fixture.server.state.withLock { $0.sessions.last })
        #expect(await session.isClosedSoon)
        gate.open()
        try await query.settled()
        try await fixture.run(query)
        #expect(query.selectedResult?.outcome == .finished)
    }

    @Test func stoppingWhileItConnectsDoesNotWait() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1")
        let gate = fixture.server.hold(.open)
        query.runAll()
        try await until { query.link.status == .connecting }
        query.stop()
        gate.open()
        try await query.settled()
        #expect(query.selectedResult?.outcome == .stopped)
        #expect(fixture.server.calls(.execute) == 0)
    }

    // MARK: More rows

    @Test func loadMoreRunsTheSameStatementWithAHigherLimit() async throws {
        let fixture = try Fixture(FakeServer([.users(250)]), rowsPerPage: 10)
        let query = try await fixture.query("SELECT * FROM users")
        try await fixture.run(query)
        let result = try #require(query.selectedResult)
        #expect(result.summary == "First 10 rows" && result.countText == "10+" && result.nextLimit == 100)
        query.loadMore()
        try await query.settled()
        #expect(result.set.rows.count == 100 && result.nextLimit == 1000)
        query.loadMore()
        try await query.settled()
        #expect(result.set.rows.count == 250 && !result.set.isTruncated && result.nextLimit == nil)
        #expect(fixture.server.executed.map(\.limit) == [10, 100, 1000])
        #expect(Set(fixture.server.executed.map(\.text)) == ["SELECT * FROM users"])
        #expect(query.results.count == 1)
    }

    @Test func aFailureWhileReadingMoreKeepsTheRows() async throws {
        let fixture = try Fixture(FakeServer([.users(250)]), rowsPerPage: 10)
        let query = try await fixture.query("SELECT * FROM users")
        try await fixture.run(query)
        fixture.server.fail(.execute, .timeout("The server took too long."))
        query.loadMore()
        try await query.settled()
        let result = try #require(query.selectedResult)
        #expect(result.outcome == .finished && result.set.rows.count == 10)
        #expect(result.reloadFailure == Failure("The server took too long."))
    }

    @Test func aChangeIsNotRunAgainToSeeMoreOfIt() async throws {
        let fixture = try fixture(rowsPerPage: 10)
        let text = "UPDATE users SET role = 'admin' WHERE id > 0 RETURNING id"
        fixture.server.answer(text, ResultSet(columns: [ResultColumn(name: "id")], rows: (0..<50).map { [.int($0)] }))
        let query = try await fixture.query(text)
        try await fixture.run(query)
        #expect(query.selectedResult?.set.isTruncated == true)
        #expect(query.selectedResult?.nextLimit == nil)
        query.loadMore()
        await settle()
        #expect(fixture.server.calls(.execute) == 1)
    }

    @Test func thereIsALimitForTheRowsOnScreen() {
        let result = StatementResult(QueryStatement(text: "SELECT 1", offset: 0), title: "", kind: .read, rowLimit: 10)
        result.start()
        result.finish(with: ResultSet(columns: [ResultColumn(name: "a")], rows: [[.null]], isTruncated: true), rowLimit: 50_000)
        #expect(result.nextLimit == StatementResult.maximumRows)
        result.finish(with: result.set, rowLimit: StatementResult.maximumRows)
        #expect(result.nextLimit == nil)
    }

    // MARK: Rows

    @Test func theInspectorAndCopyUseTheSelectedRows() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT * FROM orders")
        try await fixture.run(query)
        let result = try #require(query.selectedResult)
        #expect(result.inspectedRow == nil)
        #expect(!fixture.workspace.canPerform(.copy(.csv)))
        result.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 1))
        #expect(result.inspectedRow?.number == 2)
        #expect(result.inspectedRow?.fields[1].value == .text("li.xiaolong2@example.com"))
        #expect(result.inspectedRow?.fields.contains(where: \.isEditable) == false)
        fixture.workspace.perform(.copy(.insert))
        #expect(fixture.clipboard.text?.hasPrefix("INSERT INTO \"orders\" (\"id\"") == true)
    }

    @Test func exportsTheResult() async throws {
        let fixture = try fixture(rowsPerPage: 10)
        let query = try await fixture.query("SELECT * FROM users")
        #expect(!fixture.workspace.canPerform(.export))
        try await fixture.run(query)
        fixture.workspace.perform(.export)
        let export = try #require(query.export)
        #expect(!export.canReadAll && export.scope == .page && export.page.isTruncated)
        #expect(!fixture.workspace.canPerform(.runAll))
        let url = fixture.folder.url.appending(path: "result.csv")
        fixture.saveLocation.url = url
        export.start()
        try await until { export.phase != .choosing && !export.isRunning }
        #expect(export.phase == .finished(url, rows: 10, nil))
        #expect(fixture.saveLocation.suggestion == "Query 1.csv")
        #expect(fixture.server.calls(.execute) == 1)
        export.cancel()
        #expect(query.export == nil)
    }
}

extension Fixture {
    /// The history, once it has that many entries.
    func recorded(_ count: Int = 1) async throws -> [HistoryEntry] {
        for _ in 0..<200 {
            let entries = try await history.page().entries
            if entries.count >= count { return entries }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure("The history has fewer than \(count) entries.")
    }
}
