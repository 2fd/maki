import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

/// What the window does with what the server says that the user can do (WIN-10).
@MainActor
struct AccessTests {
    private func server(_ access: UserAccess?, _ privileges: TablePrivileges? = nil, others: [String: UserAccess] = [:]) -> FakeServer {
        var users = FakeTable.users()
        users.structure.privileges = privileges
        let server = FakeServer([users, .view()], others: others.mapValues { _ in [.users(2, name: "events")] })
        server.state.withLock { $0.access = others.merging(access.map { ["shop": $0] } ?? [:]) { _, new in new } }
        return server
    }

    private func window(_ access: UserAccess?, safeMode: SafeMode = .off, agents: AgentAccess = .readOnly, login: AgentCredentials? = nil, others: [String: UserAccess] = [:]) async throws -> Fixture {
        let server = server(access, others: others)
        let fixture = try Fixture(server, rowsPerPage: 500, connection: ConnectionConfig(
            name: "Shop", engine: .postgres, hosts: [HostPort(host: "db.example.com", port: 5432)], username: "app", password: "s3cret-pass", database: "shop", environment: .production,
            agentAccess: agents, safeMode: safeMode, agentCredentials: login))
        try await fixture.start()
        try await until { fixture.workspace.link.access == access }
        return fixture
    }

    // MARK: Safe mode and agents

    @Test func aUserThatOnlyReadsConfirmsNothing() async throws {
        let fixture = try await window(.readOnly, safeMode: .confirmWrites)
        #expect(fixture.workspace.context.safeMode == .off && fixture.workspace.connection.safeMode == .confirmWrites)
        let query = try await fixture.query("UPDATE users SET role = 'x' WHERE id = 1")
        try await fixture.run(query)
        #expect(query.confirmation == nil && fixture.server.executed.count == 1)
    }

    @Test(arguments: [UserAccess.readWrite, .administrator, nil]) func theOthersStillConfirm(_ access: UserAccess?) async throws {
        let fixture = try await window(access, safeMode: .confirmWrites)
        let query = try await fixture.query("UPDATE users SET role = 'x' WHERE id = 1")
        query.runAll()
        try await until { query.confirmation != nil }
        #expect(fixture.server.executed.isEmpty)
    }

    @Test func theReadOnlyModeOfTheUserStays() async throws {
        #expect(try await window(.readOnly, safeMode: .readOnly).workspace.context.safeMode == .readOnly)
    }

    @Test func agentsOfThatUserLoseTheirWriteAccess() async throws {
        let fixture = try await window(.readOnly, agents: .readWrite)
        try await until { fixture.limited.count == 1 }
        #expect(fixture.limited.first?.id == fixture.workspace.id)
        // The user gives it back while the window is open.
        var connection = fixture.workspace.connection
        connection.agentAccess = .readOnly
        fixture.workspace.update(connection)
        #expect(fixture.limited.count == 1)
        connection.agentAccess = .readWrite
        fixture.workspace.update(connection)
        #expect(fixture.limited.count == 2)
    }

    @Test func otherAgentsKeepTheirs() async throws {
        #expect(try await window(.readWrite, agents: .readWrite).limited.isEmpty)
        // They log in as somebody else, and nobody knows what that user can do.
        #expect(try await window(.readOnly, agents: .readWrite, login: AgentCredentials(username: "bot", password: "x")).limited.isEmpty)
    }

    @Test func eachDatabaseHasItsOwnPermissions() async throws {
        let fixture = try await window(.readWrite, safeMode: .confirmWrites, agents: .readWrite, others: ["analytics": .readOnly])
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.link.access == .readOnly }
        #expect(fixture.workspace.context.safeMode == .off)
        // Agents start in the database of the connection, where the user can write.
        #expect(fixture.limited.isEmpty)
    }

    @Test func anOldAnswerSaysNothingOfTheNewDatabase() async throws {
        let server = server(.readOnly, others: ["analytics": .readWrite]), slow = server.hold(.access)
        let fixture = try Fixture(server)
        try await fixture.start()
        #expect(fixture.workspace.link.access == nil)
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.link.database == "analytics" && fixture.workspace.link.access != nil }
        slow.open()
        await settle()
        #expect(fixture.workspace.link.access == .readWrite)
    }

    // MARK: Editing

    private func table(_ privileges: TablePrivileges?, access: UserAccess? = .readWrite) async throws -> (Fixture, TableTabModel) {
        let fixture = try Fixture(server(access, privileges))
        let table = try await fixture.open()
        try await until { fixture.workspace.link.access == access }
        return (fixture, table)
    }

    @Test func aTableThatTheUserCannotChangeIsNotEdited() async throws {
        for (privileges, access) in [(TablePrivileges(canInsert: false, canUpdate: false, canDelete: false), UserAccess.readWrite), (nil, .readOnly)] {
            let (fixture, table) = try await table(privileges, access: access)
            // Without its window, the connection closes.
            defer { withExtendedLifetime(fixture) {} }
            #expect(table.editBlocker == .permissions)
            #expect(table.content.columns.allSatisfy { !$0.isEditable })
            table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
            for command in [WorkspaceCommand.addRow, .duplicateRows, .deleteRows] { #expect(!table.canPerform(command)) }
            #expect(throws: DBError.self) { try table.commit(.text("x"), to: GridCell(row: 0, column: 1)) }
        }
    }

    @Test func onlyWhatTheUserCanDoIsOffered() async throws {
        let (fixture, table) = try await table(TablePrivileges(canInsert: true, canUpdate: false, canDelete: false))
        #expect(table.editBlocker == nil && table.missingPrivileges == "Cannot change or delete rows")
        table.select(GridSelection(rows: [1], cell: GridCell(row: 1, column: 1)))
        #expect(table.canPerform(.addRow) && table.canPerform(.duplicateRows) && !table.canPerform(.deleteRows))
        #expect(table.inspectedRow?.fields.contains(where: \.isEditable) == false)
        #expect(throws: DBError.self) { try table.commit(.text("x@example.com"), to: GridCell(row: 1, column: 1)) }
        // A row that is not saved yet can still be written and thrown away.
        fixture.edit { table.addRow() }
        let row = try #require(table.focusedCell?.row)
        #expect(table.inspectedRow?.fields[1].isEditable == true && table.canPerform(.deleteRows))
        try fixture.edit { try table.commit(.text("x@example.com"), to: GridCell(row: row, column: 1)) }
        fixture.edit { table.deleteRows([0, row]) }
        #expect(table.unsavedChangeCount == 0)
    }

    @Test func columnsThatTheUserCannotChangeAreFixed() async throws {
        let (fixture, table) = try await table(TablePrivileges(canInsert: false, canUpdate: true, canDelete: true, fixedColumns: ["email"]))
        #expect(!table.canPerform(.addRow) && table.missingPrivileges == "Cannot add rows")
        #expect(table.content.columns.first { $0.name == "email" }?.isEditable == false)
        #expect(throws: DBError.self) { try table.commit(.text("x@example.com"), to: GridCell(row: 1, column: 1)) }
        try fixture.edit { try table.commit(.text("support"), to: GridCell(row: 1, column: 2)) }
        #expect(table.unsavedChangeCount == 1)
    }

    @Test func withoutAnAnswerEverythingIsOffered() async throws {
        let (fixture, table) = try await table(nil, access: nil)
        defer { withExtendedLifetime(fixture) {} }
        #expect(table.isEditable && table.missingPrivileges == nil && table.canPerform(.addRow))
    }
}
