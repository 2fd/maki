import DBCore
import DBDesign
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct SavingTests {
    private func edited(_ fixture: Fixture) async throws -> TableTabModel {
        let table = try await fixture.open()
        try fixture.edit { try table.commit(.text("new@example.com"), to: GridCell(row: 0, column: 1)) }
        fixture.edit { table.deleteRows([1]) }
        return table
    }

    @Test func showsTheExactStatementsAndAppliesThem() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        #expect(review.text.revealed.text == """
            DELETE FROM "public"."users" WHERE "id" = 2;
            UPDATE "public"."users" SET "email" = 'new@example.com' WHERE "id" = 1;
            """)
        #expect(review.gate == .allowed)
        #expect(fixture.server.calls(.apply) == 0)
        // The sheet has to be answered first.
        for command in [WorkspaceCommand.saveChanges, .closeTab, .refresh] { #expect(!fixture.workspace.canPerform(command)) }
        review.save()
        try await until { table.review == nil && !table.isLoading }
        #expect(fixture.server.applied.map(\.changes) == [review.changes])
        #expect(table.unsavedChangeCount == 0)
        #expect(table.content.rows.count == 11)
        #expect(table.content.rows[0][1] == .text("new@example.com"))
        #expect(!fixture.undo.canUndo)
    }

    @Test func whatWasSavedIsInTheHistory() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        review.save()
        try await until { table.review == nil }
        var entries: [HistoryEntry] = []
        for _ in 0..<100 where entries.isEmpty {
            entries = try await fixture.history.page().entries
            try await Task.sleep(for: .milliseconds(10))
        }
        let entry = try #require(entries.first)
        #expect(entry.statement.hasPrefix("DELETE FROM"))
        #expect(entry.status == .succeeded && entry.origin == .user && entry.rowCount == 2 && entry.database == "shop")
    }

    @Test func cancellingKeepsTheChanges() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        _ = try await fixture.review(table)
        table.cancelReview()
        #expect(table.review == nil)
        #expect(table.unsavedChangeCount == 2)
        #expect(fixture.server.calls(.apply) == 0)
    }

    @Test func aConflictSavesNothingAndKeepsTheChanges() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        fixture.server.setRows(fixture.server.rows(of: "users").filter { $0[0] != .int(1) }, of: "users")
        review.save()
        try await until { !review.isSaving }
        #expect(review.phase == .failed(Failure("Change 2 of 2 matched 0 rows instead of one. Nothing was saved.")))
        #expect(fixture.server.rows(of: "users").count == 11)
        #expect(table.unsavedChangeCount == 2)
        #expect(review.canSave)
        table.discardAndReload()
        try await until { !table.isLoading }
        #expect(table.unsavedChangeCount == 0)
        #expect(table.content.rows.first?.first == .int(2))
    }

    @Test func anUnknownResultCannotBeRepeated() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        fixture.server.fail(.apply, .outcomeUnknown("The connection was lost while saving."))
        review.save()
        try await until { !review.isSaving }
        #expect(!review.canSave)
        review.save()
        await settle()
        #expect(fixture.server.calls(.apply) == 1)
        #expect(table.unsavedChangeCount == 2)
    }

    @Test func aFailureBeforeSendingCanBeTriedAgainByHand() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        fixture.server.fail(.apply, .connection("Connection reset."))
        review.save()
        try await until { !review.isSaving }
        #expect(fixture.server.calls(.apply) == 1)
        review.save()
        try await until { table.review == nil }
        #expect(fixture.server.applied.count == 1)
    }

    @Test func aChangeMadeWhileTheStatementsArePreparedIsInTheSheet() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let slow = fixture.server.hold(.preview)
        fixture.workspace.perform(.saveChanges)
        try await until { fixture.server.calls(.preview) == 1 }
        fixture.edit { table.deleteRows([5]) }
        slow.open()
        try await until { table.review != nil }
        #expect(table.review?.changes.changes.count == 3)
    }

    @Test func aReadOnlyModeTurnedOnMeanwhileStopsTheSave() async throws {
        let fixture = try Fixture()
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        var connection = fixture.workspace.connection
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        review.save()
        await settle()
        #expect(fixture.server.calls(.apply) == 0)
        #expect(review.phase == .reviewing)
        #expect(!review.canSave)
        #expect(review.gate == .refused(["This connection is read-only."]))
    }

    @Test func confirmWritesAsksInTheSheet() async throws {
        let fixture = try Fixture(safeMode: .confirmWrites)
        let table = try await edited(fixture)
        let review = try await fixture.review(table)
        #expect(review.gate == .needsConfirmation(["This connection asks before every write."]))
        #expect(review.canSave)
    }

    @Test func savingWithoutChangesJustGoesOn() async throws {
        let fixture = try Fixture()
        let table = try await fixture.open()
        var isDone = false
        table.saveChanges { isDone = true }
        #expect(isDone)
        #expect(!table.canPerform(.saveChanges))
    }

    @Test(arguments: [
        ("SELECT 1", SafeMode.readOnly, SafeModeGate.allowed), ("SELECT 1", .confirmWrites, .allowed), ("UPDATE t SET a = 1 WHERE id = 1", .off, .allowed),
        ("UPDATE t SET a = 1 WHERE id = 1", .confirmWrites, .needsConfirmation(["This connection asks before every write."])),
    ])
    func safeModeDecides(_ text: String, _ mode: SafeMode, _ expected: SafeModeGate) {
        #expect(SafeModeGate.decision(for: text, engine: .postgres, mode: mode) == expected)
    }

    @Test(arguments: SafeMode.allCases) func destructiveStatementsAlwaysAsk(_ mode: SafeMode) {
        for text in ["DROP TABLE users", "TRUNCATE users", "DELETE FROM users", "UPDATE users SET a = 1"] {
            switch SafeModeGate.decision(for: text, engine: .postgres, mode: mode) {
            case .allowed: Issue.record("\(text) runs without a question in \(mode)")
            case .needsConfirmation(let reasons): #expect(mode != .readOnly && !reasons.isEmpty)
            case .refused(let reasons): #expect(mode == .readOnly && !reasons.isEmpty)
            }
        }
    }
}
