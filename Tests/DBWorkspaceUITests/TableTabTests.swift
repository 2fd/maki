import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct TableTabTests {
    // MARK: Loading

    @Test func opensThePageWithItsStructure() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        #expect(table.content.rows.count == 12)
        #expect(table.content.columns[0].isPrimaryKey)
        #expect(table.content.columns.allSatisfy { $0.isEditable })
        #expect(table.total == .known(RowCount(value: 12, isEstimate: false)))
        // The page is not full, so there is nothing to count.
        #expect(fixture.server.calls(.count) == 0)
        #expect(fixture.server.requests == [BrowseRequest(object: table.object, limit: 500)])
    }

    @Test func pagesKeepTheCount() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        #expect(table.total == .known(RowCount(value: 25, isEstimate: false)))
        #expect(fixture.server.calls(.count) == 1)
        #expect(!table.canPerform(.previousPage))
        fixture.workspace.perform(.lastPage)
        try await until { !table.isLoading }
        #expect(table.content.rows.count == 5)
        #expect(table.content.firstRowNumber == 21)
        #expect(!table.canPerform(.nextPage) && !table.canPerform(.lastPage))
        fixture.workspace.perform(.previousPage)
        try await until { !table.isLoading }
        #expect(table.page?.range == 10..<20)
        fixture.workspace.perform(.firstPage)
        try await until { !table.isLoading }
        #expect(table.page?.range == 0..<10)
        #expect(fixture.server.calls(.count) == 1)
    }

    @Test func aNewPageGoesBackToTheTopAndARefreshDoesNot() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        let first = table.content.loadID
        table.select(GridSelection(rows: [4], cell: GridCell(row: 4, column: 1)))
        fixture.workspace.perform(.refresh)
        try await until { !table.isLoading }
        #expect(table.content.loadID == first)
        #expect(table.selection == GridSelection(rows: [4], cell: GridCell(row: 4, column: 1)))
        fixture.workspace.perform(.nextPage)
        try await until { !table.isLoading }
        #expect(table.content.loadID != first)
        #expect(table.selection == GridSelection())
    }

    @Test func theSelectionFollowsTheRowAfterARefresh() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        table.select(GridSelection(rows: [4], cell: GridCell(row: 4, column: 1)))
        fixture.server.setRows(Array(fixture.server.rows(of: "users").dropFirst(2)), of: "users")
        fixture.workspace.perform(.refresh)
        try await until { !table.isLoading }
        #expect(table.selection.rows == [2])
    }

    @Test func anOldAnswerNeverReplacesANewerOne() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        let slow = fixture.server.hold(.browse)
        table.sort(by: [SortOrder(column: "email")])
        try await until { fixture.server.calls(.browse) == 2 }
        table.sort(by: [SortOrder(column: "id", ascending: false)])
        try await until { !table.isLoading }
        slow.open()
        await settle()
        #expect(fixture.server.cancelled == [.browse])
        #expect(table.request.sort == [SortOrder(column: "id", ascending: false)])
        #expect(table.content.rows.first?.first == .int(12))
    }

    @Test func anOldCountNeverReplacesANewerOne() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let slow = fixture.server.hold(.count)
        try await fixture.start()
        fixture.workspace.open(fixture.ref("users"), isPreview: true)
        let table = try fixture.table()
        try await until { table.total == .counting }
        #expect(table.content.rows.count == 10)
        table.filter.match(.text("admin"), column: "role")
        table.applyFilter()
        try await until { !table.isLoading }
        slow.open()
        await settle()
        #expect(table.total == .known(RowCount(value: 1, isEstimate: false)))
    }

    @Test func aClosedTabIgnoresTheAnswer() async throws {
        let fixture = try Fixture()
        try await fixture.start()
        let slow = fixture.server.hold(.browse)
        fixture.workspace.open(fixture.ref("users"), isPreview: true)
        let table = try fixture.table()
        try await until { fixture.server.calls(.browse) == 1 }
        fixture.workspace.perform(.closeTab)
        slow.open()
        await settle()
        #expect(table.page == nil)
    }

    @Test func stoppingLeavesAWayBack() async throws {
        let fixture = try Fixture()
        try await fixture.start()
        let slow = fixture.server.hold(.browse)
        defer { slow.open() }
        fixture.workspace.open(fixture.ref("users"), isPreview: true)
        let table = try fixture.table()
        try await until { fixture.server.calls(.browse) == 1 }
        #expect(fixture.workspace.canPerform(.stop))
        fixture.workspace.perform(.stop)
        #expect(table.failure?.reason == Failure("Loading was stopped."))
        #expect(!fixture.workspace.canPerform(.stop))
        table.retry()
        try await until { table.page != nil }
        #expect(table.failure == nil)
    }

    @Test func aRequestThatFailsKeepsTheRowsAndTheOrder() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.server.fail(.browse, .server(ServerError(message: "could not sort", code: "53200", detail: "Out of memory.", hint: "Add an index.")))
        table.sort(by: [SortOrder(column: "notes")])
        try await until { !table.isLoading }
        #expect(table.failure?.reason == Failure("could not sort (53200)", detail: "Out of memory.\nHint: Add an index."))
        #expect(table.content.rows.count == 12)
        #expect(table.request.sort.isEmpty)
        table.retry()
        try await until { !table.isLoading }
        #expect(table.request.sort == [SortOrder(column: "notes")])
        #expect(table.failure == nil)
    }

    @Test func aDroppedConnectionIsNotNoticed() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        await fixture.server.dropSessions()
        fixture.workspace.perform(.refresh)
        try await until { !table.isLoading }
        #expect(table.failure == nil)
        #expect(fixture.server.calls(.open) == 2)
    }

    @Test func aFailedCountIsJustUnknown() async throws {
        let server = FakeServer([.users(25)])
        server.fail(.count, .timeout("Too slow."))
        let fixture = try Fixture(server, rowsPerPage: 10)
        let table = try await fixture.open()
        #expect(table.total == .unknown)
        #expect(table.canPerform(.nextPage))
        #expect(!table.canPerform(.lastPage))
    }

    @Test func anAbsurdCountIsHarmless() async throws {
        let server = FakeServer([.users(25)])
        server.state.withLock { $0.count = .max }
        let fixture = try Fixture(server, rowsPerPage: 10)
        let table = try await fixture.open()
        fixture.workspace.perform(.lastPage)
        try await until { !table.isLoading }
        #expect(!table.pageText.isEmpty && !table.rowsText.isEmpty)
        #expect(!table.canPerform(.nextPage))
    }

    @Test func rowsThatDoNotFitTheColumnsAreHarmless() async throws {
        var users = FakeTable.users(3)
        users.rows = [[.int(1)], [], Array(repeating: .text("extra"), count: 30)]
        let fixture = try Fixture(FakeServer([users]))
        let table = try await fixture.open()
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 8)))
        #expect(table.inspectedRow?.fields.count == 9)
        for command in [WorkspaceCommand.filterByValue, .duplicateRows, .copy(.json), .deleteRows] { fixture.edit { fixture.workspace.perform(command) } }
        #expect(table.content.columns.count == 9)
    }

    @Test func equalRowsHaveAnOrderWithAUniqueKeyToo() async throws {
        var users = FakeTable.users(25)
        for index in users.structure.columns.indices { users.structure.columns[index].isPrimaryKey = false }
        let fixture = try Fixture(FakeServer([users]), rowsPerPage: 10)
        let table = try await fixture.open()
        #expect(table.staged.identity == ["email"])
        table.sort(by: [SortOrder(column: "role")])
        try await until { !table.isLoading }
        #expect(fixture.server.requests.last?.sort == [SortOrder(column: "role"), SortOrder(column: "email")])
        // The user did not ask for it, so the header does not show it.
        #expect(table.request.sort == [SortOrder(column: "role")])
        table.sort(by: [SortOrder(column: "email", ascending: false)])
        try await until { !table.isLoading }
        #expect(fixture.server.requests.last?.sort == [SortOrder(column: "email", ascending: false)])
    }

    @Test func collectionsAreSortedOnlyByWhatTheUserChose() async throws {
        let fixture = try Fixture(FakeServer([.customers()]), engine: .mongodb)
        let table = try await fixture.open("customers")
        table.sort(by: [SortOrder(column: "status")])
        try await until { !table.isLoading }
        #expect(fixture.server.requests.last?.sort == [SortOrder(column: "status")])
    }

    // MARK: Counting

    @Test func aLongCountBlocksNothing() async throws {
        let fixture = try Fixture(FakeServer([.users(25), .users(3, name: "orders")]), rowsPerPage: 10)
        try await fixture.start()
        let slow = fixture.server.hold(.count)
        fixture.workspace.open(fixture.ref("users"))
        let users = try fixture.table()
        try await until { fixture.server.calls(.count) == 1 }
        // Its session has nothing else to do.
        #expect(fixture.server.calls(.open) == 2)
        #expect(fixture.workspace.context.counting.sessionNumber == 1 && fixture.workspace.link.sessionNumber == 1)
        let orders = try await fixture.open("orders")
        try fixture.edit { try orders.commit(.text("new@example.com"), to: GridCell(row: 0, column: 1)) }
        try await fixture.review(orders).save()
        try await until { orders.review == nil && !orders.isLoading }
        #expect(users.total == .counting)
        slow.open()
        try await until { users.total == .known(RowCount(value: 25, isEstimate: false)) }
        // It goes with the window.
        fixture.workspace.close()
        for session in fixture.server.state.withLock(\.sessions) { #expect(await session.isClosedSoon) }
    }

    @Test func aCountHasATimeLimit() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        fixture.workspace.context.countingLimit = .milliseconds(20)
        let slow = fixture.server.hold(.count)
        fixture.server.fail(.count, .cancelled)
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.state.withLock(\.cancelRequests) == [.count] }
        slow.open()
        try await until { table.total == .unknown }
        #expect(table.content.rows.count == 10 && table.failure == nil)
    }

    @Test func countsFollowTheDatabaseOfTheWindow() async throws {
        let fixture = try Fixture(FakeServer([.users(25)], others: ["analytics": [.users(40, name: "events")]]), rowsPerPage: 10)
        #expect(try await fixture.open().total == .known(RowCount(value: 25, isEstimate: false)))
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.catalog.objects.value?.first?.ref.name == "events" }
        #expect(try await fixture.open("events").total == .known(RowCount(value: 40, isEstimate: false)))
    }

    // MARK: Pages that the server cuts

    @Test func aPageThatWasCutIsNotTheEndOfTheTable() async throws {
        let server = FakeServer([.users(50)])
        server.state.withLock { $0.largestAnswer = 12 }
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        #expect(table.content.rows.count == 12)
        #expect(table.page?.result.notices == ["The result was cut at 512 MB."])
        #expect(table.total == .known(RowCount(value: 50, isEstimate: false)))
        #expect(table.rowsText == "1–12 of 50 rows")
        for expected in [12..<24, 24..<36, 36..<48, 48..<50] {
            #expect(table.canPerform(.nextPage))
            fixture.workspace.perform(.nextPage)
            try await until { !table.isLoading }
            #expect(table.page?.range == expected)
        }
        #expect(!table.canPerform(.nextPage))
        #expect(table.pageText == "From row 49")
        #expect(table.content.rows.last?.first == .int(50))
    }

    @Test func aPageThatWasCutWithoutACountStillHasANextOne() async throws {
        let server = FakeServer([.users(50)])
        server.state.withLock { $0.largestAnswer = 12 }
        server.fail(.count, .timeout("Too slow."))
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        #expect(table.total == .unknown)
        fixture.workspace.perform(.nextPage)
        try await until { !table.isLoading }
        #expect(table.page?.range == 12..<24)
    }

    // MARK: Filters

    @Test func aFilterStartsAtTheFirstPageAndCountsAgain() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        fixture.workspace.perform(.nextPage)
        try await until { !table.isLoading }
        fixture.workspace.perform(.toggleFilters)
        #expect(table.isFilterBarVisible)
        #expect(table.filter.conditions.map(\.column) == ["id"])
        table.filter.match(.text("admin"), column: "role")
        table.applyFilter()
        try await until { !table.isLoading }
        #expect(table.page?.range == 0..<1)
        #expect(table.total == .known(RowCount(value: 1, isEstimate: false)))
        table.clearFilter()
        try await until { !table.isLoading && table.total != .counting }
        #expect(table.total == .known(RowCount(value: 25, isEstimate: false)))
        #expect(table.request.filter == .none)
    }

    @Test func aWrongFilterSaysWhyAndKeepsTheRows() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        table.filter = FilterDraft(mode: .text, text: "id IN (1")
        table.applyFilter()
        try await until { !table.isLoading }
        #expect(table.failure?.reason.message == "There is a “(” without its “)”.")
        #expect(table.failure?.isAboutFilter == true)
        #expect(table.total == .known(RowCount(value: 12, isEstimate: false)))
        #expect(table.request.filter == .none)
        #expect(table.filter.text == "id IN (1")
        #expect(table.content.rows.count == 12)
    }

    @Test func theFocusedValueBecomesAFilter() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        #expect(!table.canPerform(.filterByValue))
        table.select(GridSelection(rows: [2], cell: GridCell(row: 2, column: 4)))
        fixture.workspace.perform(.filterByValue)
        try await until { !table.isLoading }
        #expect(table.filter.conditions.map(\.op) == [.isNull])
        #expect(table.content.rows.allSatisfy { $0[4].isNull })
        #expect(table.isFilterBarVisible)
    }

    // MARK: Editing

    @Test func editsAreParsedAndUndone() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        try fixture.edit { try table.commit(.text("7.25"), to: GridCell(row: 0, column: 4)) }
        #expect(table.content.rows[0][4] == .decimal("7.25"))
        #expect(table.content.rowStatus == [0: .edited])
        #expect(fixture.undo.undoActionName == "Edit balance")
        #expect(throws: DBError.self) { try table.commit(.text("seven"), to: GridCell(row: 0, column: 4)) }
        #expect(throws: DBError.self) { try table.commit(.null, to: GridCell(row: 0, column: 1)) }
        fixture.edit { table.deleteRows([3]) }
        #expect(table.unsavedChangeCount == 2)
        fixture.undo.undo()
        #expect(table.content.rowStatus == [0: .edited])
        fixture.undo.undo()
        #expect(table.unsavedChangeCount == 0)
        fixture.undo.redo()
        #expect(table.content.rows[0][4] == .decimal("7.25"))
        #expect(table.content.loadID == 1)
    }

    @Test func aNewRowIsSelectedWhereTheUserStartsToType() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.edit { fixture.workspace.perform(.addRow) }
        #expect(table.selection == GridSelection(rows: [12], cell: GridCell(row: 12, column: 1)))
        fixture.undo.undo()
        #expect(table.selection == GridSelection())
        table.select(GridSelection(rows: [1, 2], cell: GridCell(row: 1, column: 0)))
        fixture.edit { fixture.workspace.perform(.duplicateRows) }
        #expect(table.selection.rows == [12, 13])
        #expect(table.content.rows[13][1] == table.content.rows[2][1])
    }

    @Test func deletedRowsCanBeRestored() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        table.select(GridSelection(rows: [0, 1], cell: GridCell(row: 0, column: 0)))
        #expect(!table.canPerform(.restoreRows))
        fixture.edit { fixture.workspace.perform(.deleteRows) }
        #expect(table.canPerform(.restoreRows) && !table.canPerform(.deleteRows))
        fixture.edit { fixture.workspace.perform(.restoreRows) }
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func discardingCanBeUndone() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        fixture.edit { fixture.workspace.perform(.discardChanges) }
        #expect(table.unsavedChangeCount == 0)
        #expect(fixture.workspace.context.prompt == nil)
        fixture.undo.undo()
        #expect(table.unsavedChangeCount == 1)
    }

    @Test func loadingOtherRowsAsksFirst() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        fixture.workspace.perform(.nextPage)
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.reason == .reload)
        #expect(!table.isLoading)
        prompt.discard()
        fixture.workspace.context.prompt = nil
        try await until { !table.isLoading }
        #expect(table.page?.range == 10..<20)
        #expect(!fixture.undo.canUndo)
    }

    @Test func theTotalIsNewAfterSavingOnTheWayToAnotherPage() async throws {
        let fixture = try Fixture(FakeServer([.users(32)]), rowsPerPage: 10)
        let table = try await fixture.open()
        fixture.edit { table.deleteRows([0, 1, 2]) }
        fixture.workspace.perform(.nextPage)
        let save = try #require(fixture.workspace.context.prompt?.save)
        fixture.workspace.context.prompt = nil
        save()
        try await until { table.review != nil }
        table.review?.save()
        try await until { table.review == nil && !table.isLoading && table.total != .counting }
        #expect(table.page?.range == 10..<20)
        #expect(table.total == .known(RowCount(value: 29, isEstimate: false)))
    }

    @Test(arguments: [("log", EditBlocker.noIdentity), ("active_users", .kind(.view))])
    func rowsWithoutAKeyAndViewsCannotBeEdited(_ name: String, _ blocker: EditBlocker) async throws {
        let fixture = try Fixture(FakeServer([.users(), .log(), .view()]))
        let table = try await fixture.open(name)
        #expect(table.editBlocker == blocker)
        #expect(table.content.columns.allSatisfy { !$0.isEditable })
        for command in [WorkspaceCommand.addRow, .deleteRows, .duplicateRows] { #expect(!table.canPerform(command)) }
        #expect(throws: DBError.self) { try table.commit(.text("x"), to: GridCell(row: 0, column: 0)) }
        table.deleteRows([0])
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func aReadOnlyConnectionCannotEdit() async throws {
        let fixture = try Fixture(safeMode: .readOnly)
        let table = try await fixture.open()
        #expect(table.editBlocker == .safeMode)
        #expect(!table.canPerform(.addRow))
    }

    @Test func withoutTheStructureTheRowsAreShownButNotEdited() async throws {
        let fixture = try Fixture()
        fixture.server.fail(.describe, .server(ServerError(message: "permission denied", code: "42501")))
        let table = try await fixture.open()
        #expect(table.content.rows.count == 12)
        #expect(table.editBlocker == .structureUnavailable("permission denied (42501)"))
        fixture.workspace.perform(.refresh)
        try await until { !table.isLoading }
        #expect(table.isEditable)
    }

    // MARK: Changes while rows are loading

    @Test func anEditMadeDuringARefreshMovesToTheNewRows() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        let slow = fixture.server.hold(.browse)
        fixture.server.setRows(Array(fixture.server.rows(of: "users").dropFirst()), of: "users")
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.calls(.browse) == 2 }
        try fixture.edit { try table.commit(.text("mine@example.com"), to: GridCell(row: 2, column: 1)) }
        fixture.edit { table.deleteRows([4]) }
        fixture.edit { table.addRow() }
        slow.open()
        try await until { !table.isLoading }
        #expect(table.content.rows.count == 12)
        #expect(table.content.rows[1][1] == .text("mine@example.com"))
        #expect(table.content.rowStatus == [1: .edited, 3: .deleted, 11: .inserted])
        #expect(table.staged.changes.first == .delete(identity: ["id": .int(5)]))
    }

    @Test func anEditMadeWhileThePageChangesKeepsThePage() async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        let slow = fixture.server.hold(.browse)
        fixture.workspace.perform(.nextPage)
        try await until { fixture.server.calls(.browse) == 2 }
        try fixture.edit { try table.commit(.text("mine@example.com"), to: GridCell(row: 2, column: 1)) }
        slow.open()
        try await until { !table.isLoading }
        #expect(table.page?.range == 0..<10)
        #expect(table.content.rows[2][1] == .text("mine@example.com"))
        #expect(table.total == .known(RowCount(value: 25, isEstimate: false)))
        #expect(table.failure?.reason.message == "You changed rows that the new answer does not have, so the old rows stay.")
        // Without the change, the page can come.
        fixture.edit { fixture.workspace.perform(.discardChanges) }
        table.retry()
        try await until { table.page?.range == 10..<20 }
        #expect(table.failure == nil)
    }

    @Test(arguments: [WorkspaceCommand.refresh, .nextPage]) func whatIsBeingTypedInTheInspectorStaysWithItsRow(_ command: WorkspaceCommand) async throws {
        let fixture = try Fixture(FakeServer([.users(25)]), rowsPerPage: 10)
        let table = try await fixture.open()
        table.select(GridSelection(rows: [3], cell: GridCell(row: 3, column: 1)))
        // Another row goes first: the same one is still in the page, in another place.
        var slow = fixture.server.hold(.browse)
        fixture.server.setRows(Array(fixture.server.rows(of: "users").dropFirst()), of: "users")
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.calls(.browse) == 2 }
        table.drafts.write("typed@example.com", in: 1)
        slow.open()
        try await until { !table.isLoading }
        #expect(table.selection.rows == [2] && table.drafts.texts == [1: "typed@example.com"])
        #expect(table.failure == nil)
        // And now it leaves the page.
        table.drafts.reset()
        slow = fixture.server.hold(.browse)
        fixture.server.setRows(Array(fixture.server.rows(of: "users").dropFirst(5)), of: "users")
        fixture.workspace.perform(command)
        try await until { fixture.server.calls(.browse) == 3 }
        table.drafts.write("typed@example.com", in: 1)
        slow.open()
        try await until { !table.isLoading }
        #expect(table.drafts.texts == [1: "typed@example.com"] && table.unsavedChangeCount == 1)
        #expect(table.selection.rows == [2] && table.content.rows[2][0] == .int(4))
        #expect(table.failure != nil)
    }

    @Test func aRowJustSavedWaitsForItsKey() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        try fixture.edit { try table.commit(.text("new@example.com"), to: GridCell(row: 12, column: 1)) }
        let review = try await fixture.review(table)
        let slow = fixture.server.hold(.browse)
        review.save()
        try await until { table.review == nil }
        #expect(table.content.rows.count == 13)
        #expect(throws: DBError.self) { try table.commit(.text("x"), to: GridCell(row: 12, column: 1)) }
        table.deleteRows([12])
        #expect(table.unsavedChangeCount == 0)
        slow.open()
        try await until { !table.isLoading }
        #expect(table.content.rows[12][0] == .int(13))
        try fixture.edit { try table.commit(.text("x"), to: GridCell(row: 12, column: 1)) }
        #expect(table.unsavedChangeCount == 1)
    }

    // MARK: Copy

    @Test func copiesTheSelectedRowsInEachFormat() async throws {
        let fixture = try Fixture(FakeServer([.log(3)]))
        let table = try await fixture.open("log")
        table.select(GridSelection(rows: [0, 2], cell: GridCell(row: 0, column: 0)))
        let expected: [CopyFormat: String] = [
            .tsv: "message\tlevel\nMessage 0\t0\nMessage 2\t2\n",
            .csv: "message,level\r\nMessage 0,0\r\nMessage 2,2\r\n",
            .json: "[\n  {\"message\": \"Message 0\", \"level\": 0},\n  {\"message\": \"Message 2\", \"level\": 2}\n]\n",
            .insert: "INSERT INTO \"public\".\"log\" (\"message\", \"level\") VALUES ('Message 0', 0);\nINSERT INTO \"public\".\"log\" (\"message\", \"level\") VALUES ('Message 2', 2);\n",
            .markdown: "| message | level |\n| --- | ---: |\n| Message 0 | 0 |\n| Message 2 | 2 |\n",
        ]
        for format in CopyFormat.allCases {
            fixture.workspace.perform(.copy(format))
            #expect(fixture.clipboard.text == expected[format])
        }
    }

    @Test func copiesTheColumnsInTheOrderOfTheScreen() async throws {
        let fixture = try Fixture(FakeServer([.log(1)]))
        let table = try await fixture.open("log")
        table.layout.order = [1, 0]
        table.select(GridSelection(rows: [0]))
        fixture.workspace.perform(.copy(.tsv))
        #expect(fixture.clipboard.text == "level\tmessage\n0\tMessage 0\n")
    }

    @Test func insertIsOnlyForSQL() {
        #expect(CopyFormat.options(for: .mongodb) == [.tsv, .csv, .json, .markdown])
        #expect(CopyFormat.insert.exportFormat(engine: .mongodb, object: ObjectRef(name: "users")) == nil)
    }

    // MARK: Inspector

    @Test func theInspectorShowsOneRow() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        #expect(table.inspectedRow == nil)
        table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
        let row = try #require(table.inspectedRow)
        #expect(row.number == 2)
        #expect(row.fields.map(\.column.name) == FakeTable.userColumns.map(\.name))
        #expect(row.fields.allSatisfy { $0.isEditable })
        table.select(GridSelection(rows: [1, 2], cell: GridCell(row: 1, column: 1)))
        #expect(table.inspectedRow == nil)
    }

    @Test func aDraftIsSavedWhenTheUserLeavesTheRow() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
        table.drafts.write("typed@example.com", in: 1)
        fixture.edit { table.select(GridSelection(rows: [3], cell: GridCell(row: 3, column: 1))) }
        #expect(table.content.rows[0][1] == .text("typed@example.com"))
        #expect(table.drafts.isEmpty)
    }

    @Test func whatIsBeingWrittenIsAChangeToo() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        table.select(GridSelection(rows: [0], cell: GridCell(row: 0, column: 1)))
        table.drafts.write("typed@example.com", in: 1)
        #expect(fixture.workspace.unsavedChangeCount == 1)
        #expect(fixture.workspace.closingQuestion?.title == "Close the window and discard 1 change?")
        // ⌘S takes it, as it does with an open cell.
        #expect(fixture.workspace.canPerform(.saveChanges))
        let review = try await fixture.edit { try await fixture.review(table) }
        #expect(review.summary == StagedRows.Summary(updated: 1))
        table.cancelReview()
        // Another field of the same row is not another change.
        table.drafts.write("7", in: 4)
        #expect(table.unsavedChangeCount == 1)
        fixture.edit { fixture.workspace.perform(.discardChanges) }
        #expect(fixture.workspace.unsavedChangeCount == 0 && table.drafts.isEmpty)
        #expect(fixture.workspace.closingQuestion == nil)
    }

    @Test func anInvalidDraftKeepsTheUserInTheRow() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        let old = GridSelection(rows: [0], cell: GridCell(row: 0, column: 4))
        table.select(old)
        table.drafts.write("seven", in: 4)
        table.select(GridSelection(rows: [3], cell: GridCell(row: 3, column: 4)))
        try await until { table.selection == old }
        #expect(table.drafts.errors[4] == "“seven” is not a number.")
        // Nor can the changes be saved without it.
        fixture.workspace.perform(.showStructure)
        #expect(table.face == .data)
        table.drafts.write("7", in: 4)
        #expect(table.drafts.errors.isEmpty)
        fixture.edit { fixture.workspace.perform(.showStructure) }
        #expect(table.content.rows[0][4] == .decimal("7"))
        #expect(table.face == .structure)
    }

    @Test func aNewRowShowsWhatTheServerWillChoose() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        try fixture.edit { try table.commit(.text("a@b.c"), to: GridCell(row: 12, column: 1)) }
        let fields = try #require(table.inspectedRow?.fields)
        #expect(fields[0].isServerDefault && !fields[1].isServerDefault)
        fixture.edit { table.revert(GridCell(row: 12, column: 1)) }
        #expect(table.inspectedRow?.fields[1].isServerDefault == true)
    }
}

@MainActor
struct StatusTextTests {
    @Test func saysWhichRowsAreOnScreen() async throws {
        let fixture = try Fixture(FakeServer([.users(25), .users(0, name: "empty"), .users(1, name: "one")]), rowsPerPage: 10)
        let users = try await fixture.open("users")
        #expect(users.rowsText == "1–10 of 25 rows" && users.pageText == "Page 1 of 3")
        fixture.workspace.perform(.lastPage)
        try await until { !users.isLoading }
        #expect(users.rowsText == "21–25 of 25 rows" && users.pageText == "Page 3 of 3")
        let filter = FilterDraft(conditions: [FilterCondition(column: "role", value: "admin")])
        users.filter = filter
        users.applyFilter()
        try await until { !users.isLoading }
        #expect(users.rowsText == "1 matching row")
        #expect(try await fixture.open("empty").rowsText == "No rows")
        #expect(try await fixture.open("one").rowsText == "1 row")
    }

    @Test func theStructureHasItsOwnText() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        #expect(table.structureText == "9 columns · 3 indexes")
        let collection = try Fixture(FakeServer([.collection([#"{"_id":1}"#])]), engine: .mongodb)
        #expect(try await collection.open("things").structureText == "1 field · 0 indexes")
    }

    @Test(arguments: [(Duration.microseconds(300), "<1 ms"), (.microseconds(23_400), "23 ms"), (.seconds(2), "2 s")]) func durationsAreShort(_ duration: Duration, _ text: String) {
        #expect(duration.shortText == text)
    }
}
