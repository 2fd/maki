import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct WorkspaceTests {
    private let tables = [FakeTable.users(), .users(3, name: "orders"), .users(2, name: "products"), .log(), .view()]

    private var titles: (WorkspaceModel) -> [String] { { $0.tabs.map(\.model.title) } }

    // MARK: Connection and catalog

    @Test func startLoadsTheObjectsOfThePublicSchema() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        server.state.withLock { $0.schemas = ["audit", "public"] }
        let fixture = try Fixture(server)
        try await fixture.start()
        let catalog = fixture.workspace.catalog
        #expect(catalog.schema == "public")
        #expect(catalog.objects.value?.map(\.ref.name) == ["active_users", "log", "orders", "products", "users"])
        #expect(catalog.databases == ["analytics", "shop"])
        fixture.workspace.start()
        #expect(!catalog.objects.isLoading)
    }

    @Test func aFailedConnectionIsShownAndCanBeTriedAgain() async throws {
        let server = FakeServer(tables)
        server.fail(.open, .connection("Connection refused."))
        let fixture = try Fixture(server)
        fixture.workspace.start()
        try await until { fixture.workspace.catalog.objects.failure != nil }
        #expect(fixture.workspace.catalog.objects.failure == Failure("Connection refused."))
        // One failed try is enough to know.
        await settle()
        #expect(server.calls(.open) == 1)
        fixture.workspace.reconnect()
        try await until { fixture.workspace.catalog.objects.value != nil }
        #expect(fixture.workspace.catalog.objects.failure == nil)
    }

    @Test func theListOfAnOldSchemaNeverReplacesANewerOne() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        try await fixture.start()
        let slow = server.hold(.listObjects)
        fixture.workspace.perform(.refresh)
        try await until { server.calls(.listObjects) == 2 }
        fixture.workspace.catalog.selectSchema("audit")
        try await until { !fixture.workspace.catalog.objects.isLoading }
        slow.open()
        await settle()
        #expect(fixture.workspace.catalog.schema == "audit")
        #expect(fixture.workspace.catalog.objects.value == [])
    }

    @Test func aServerThatHidesTheListOfDatabasesStillWorks() async throws {
        let server = FakeServer(tables)
        server.fail(.listDatabases, .server(ServerError(message: "permission denied", code: "42501")))
        let fixture = try Fixture(server)
        fixture.workspace.start()
        try await until { server.calls(.listDatabases) == 1 && fixture.workspace.catalog.objects.value != nil }
        #expect(fixture.workspace.catalog.objects.failure == nil)
    }

    // MARK: Tabs

    @Test func oneClickReusesThePreviewTabAndTwoKeepIt() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        let workspace = fixture.workspace
        workspace.open(fixture.ref("users"), isPreview: true)
        workspace.open(fixture.ref("orders"), isPreview: true)
        #expect(titles(workspace) == ["orders"])
        workspace.open(fixture.ref("orders"), isPreview: false)
        #expect(!workspace.tabs[0].isPreview)
        workspace.open(fixture.ref("products"), isPreview: true)
        #expect(titles(workspace) == ["orders", "products"])
        workspace.open(fixture.ref("orders"), isPreview: true)
        #expect(workspace.selectedTab?.model.title == "orders")
        #expect(workspace.tabs.count == 2)
    }

    @Test func workInAPreviewTabKeepsIt() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let table = try await fixture.open("users", isPreview: true)
        #expect(fixture.workspace.tabs[0].isPreview)
        fixture.edit { table.addRow() }
        #expect(!fixture.workspace.tabs[0].isPreview)
        let other = try await fixture.open("orders", isPreview: true)
        other.filter.match(.int(1), column: "id")
        other.applyFilter()
        #expect(!fixture.workspace.tabs[1].isPreview)
    }

    @Test func closingSelectsTheNextTabAndThenThePreviousOne() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        let workspace = fixture.workspace
        for name in ["users", "orders", "products"] { workspace.open(fixture.ref(name), isPreview: false) }
        workspace.perform(.selectTab(1))
        workspace.perform(.closeTab)
        #expect(workspace.selectedTab?.model.title == "products")
        workspace.perform(.closeTab)
        #expect(workspace.selectedTab?.model.title == "users")
        workspace.perform(.closeTab)
        #expect(workspace.tabs.isEmpty && workspace.selectedTab == nil)
        #expect(!workspace.canPerform(.closeTab))
    }

    @Test func tabCommandsGoAround() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        let workspace = fixture.workspace
        #expect(!workspace.canPerform(.nextTab))
        for name in ["users", "orders", "products"] { workspace.open(fixture.ref(name), isPreview: false) }
        workspace.perform(.nextTab)
        #expect(workspace.selectedTab?.model.title == "users")
        workspace.perform(.previousTab)
        #expect(workspace.selectedTab?.model.title == "products")
        workspace.perform(.selectTab(8))
        #expect(workspace.selectedTab?.model.title == "products")
    }

    @Test func aNewTabOpensNextToTheSelectedOne() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.start()
        let workspace = fixture.workspace
        workspace.open(fixture.ref("users"), isPreview: false)
        workspace.open(fixture.ref("orders"), isPreview: false)
        workspace.perform(.selectTab(0))
        workspace.open(fixture.ref("log"), isPreview: false)
        #expect(titles(workspace) == ["users", "log", "orders"])
    }

    // MARK: Changes that are not saved

    @Test func closingATabWithChangesAsks() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        fixture.workspace.perform(.closeTab)
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Save 1 change to “users”?")
        #expect(fixture.workspace.tabs.count == 1)
        #expect(!fixture.workspace.canPerform(.closeTab))
        fixture.workspace.context.prompt = nil
        #expect(fixture.workspace.unsavedChangeCount == 1)
        fixture.workspace.perform(.closeTab)
        fixture.workspace.context.prompt?.discard()
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func savingFromTheQuestionClosesTheTabOnlyIfItWorks() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        try fixture.edit { try table.commit(.text("new@example.com"), to: GridCell(row: 0, column: 1)) }
        fixture.workspace.perform(.closeTab)
        let save = try #require(fixture.workspace.context.prompt?.save)
        fixture.workspace.context.prompt = nil
        save()
        try await until { table.review != nil }
        #expect(fixture.workspace.tabs.count == 1)
        table.review?.save()
        try await until { fixture.workspace.tabs.isEmpty }
        #expect(server.rows(of: "users")[0][1] == .text("new@example.com"))
    }

    @Test func theQuestionCanBeTurnedOff() async throws {
        let fixture = try Fixture(FakeServer(tables))
        fixture.settings.confirmsDiscardingChanges = false
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        fixture.workspace.perform(.closeTab)
        #expect(fixture.workspace.context.prompt == nil)
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func closingSeveralTabsAsksOnceForAllTheirChanges() async throws {
        let fixture = try Fixture(FakeServer(tables))
        for name in ["users", "orders"] {
            let table = try await fixture.open(name)
            fixture.edit { table.addRow() }
        }
        _ = try await fixture.open("log")
        fixture.workspace.closeTabs(Set(fixture.workspace.tabs.map(\.id)))
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Discard 2 changes?")
        #expect(prompt.save == nil)
        prompt.discard()
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func undoGoesBackToTheTabThatItChanges() async throws {
        let fixture = try Fixture(FakeServer(tables))
        let table = try await fixture.open("users")
        fixture.edit { table.addRow() }
        _ = try await fixture.open("orders")
        fixture.undo.undo()
        #expect(fixture.workspace.selectedTab?.model === table)
        #expect(fixture.workspace.unsavedChangeCount == 0)
    }

    @Test func theNumberInTheSidebarSaysThatItIsAnEstimate() {
        func text(_ rows: Int?) -> String? { ObjectInfo(ref: ObjectRef(name: "users"), estimatedRows: rows).rowsText }
        #expect(text(1_100) == "~\(1_100.formatted(.number.notation(.compactName)))")
        #expect(text(0) == "~0" && text(nil) == nil && text(-1) == nil)
    }

    // MARK: Databases

    @Test func changingTheDatabaseClosesItsTables() async throws {
        let server = FakeServer(tables, others: ["analytics": [.users(1, name: "events")]])
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        fixture.workspace.useDatabase("analytics")
        #expect(fixture.workspace.link.database == "shop")
        fixture.workspace.context.prompt?.discard()
        #expect(fixture.workspace.tabs.isEmpty)
        try await until { fixture.workspace.catalog.objects.value?.map(\.ref.name) == ["events"] }
        #expect(fixture.workspace.link.database == "analytics")
    }

    @Test func aDatabaseThatCannotBeUsedLeavesTheOldOne() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        let fixture = try Fixture(server)
        try await fixture.start()
        server.fail(.useDatabase, .server(ServerError(message: "permission denied for database", code: "42501")))
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.failure != nil }
        #expect(fixture.workspace.failure == Failure("The database could not be changed", detail: "permission denied for database (42501)"))
        try await until { fixture.workspace.catalog.objects.value?.count == 5 }
        #expect(fixture.workspace.link.database == "shop")
    }

    @Test func aServerWithoutADatabaseOffersThem() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        let fixture = try Fixture(server, engine: .mysql, database: nil)
        try await fixture.start()
        let workspace = fixture.workspace
        #expect(workspace.link.database == nil && workspace.catalog.objects.value == [])
        #expect(workspace.hasNoDatabase && workspace.canChooseDatabase)
        #expect(workspace.canPerform(.switchDatabase))
        workspace.perform(.switchDatabase)
        let palette = try #require(workspace.palette)
        #expect(palette.items.map(\.title) == ["analytics", "shop"] && !palette.items.contains { $0.isCurrent })
        palette.query = "shop"
        palette.choose()
        try await until { workspace.catalog.objects.value?.isEmpty == false }
        #expect(workspace.link.database == "shop" && !workspace.hasNoDatabase)
    }

    @Test func aDatabaseThatIsGoneDoesNotKeepTheWindowOut() async throws {
        let server = FakeServer(tables, others: ["analytics": [.users(1, name: "events")]])
        let fixture = try Fixture(server, engine: .mysql)
        try await fixture.start()
        fixture.workspace.useDatabase("analytics")
        try await until { fixture.workspace.catalog.objects.value?.map(\.ref.name) == ["events"] }
        let table = try await fixture.open("events")
        let query = try await fixture.query("SELECT 1")
        server.state.withLock { $0.databases["analytics"] = nil }
        fixture.workspace.reconnect()
        try await until { fixture.workspace.catalog.objects.value?.count == 5 }
        #expect(fixture.workspace.link.database == "shop")
        #expect(fixture.workspace.failure?.message == "The database “analytics” cannot be used any more")
        // What belongs to it does not reach the other one.
        table.perform(.refresh)
        try await until { !table.isLoading }
        #expect(table.failure != nil)
        // Nor does a statement, however many times it runs, until the user moves the tab.
        for _ in 0..<2 {
            try await fixture.run(query)
            #expect(query.selectedResult?.outcome == .failed(Failure("Unknown database 'analytics' (1049)")))
            #expect(query.database == "analytics" && query.isInAnotherDatabase)
        }
        #expect(server.calls(.execute) == 0)
        query.useDatabaseOfWindow()
        try await until { !query.isInAnotherDatabase }
        try await fixture.run(query)
        #expect(server.executed.map(\.database) == ["shop"])
    }

    /// Dropped and restored from a copy: meanwhile a statement fails, and never goes to the database where the connection starts.
    @Test(arguments: [Engine.postgres, .mysql], [true, false]) func aDatabaseThatComesBackIsTheOnlyOneThatGetsTheStatement(_ engine: Engine, _ isNewTab: Bool) async throws {
        let server = FakeServer(tables, others: ["staging": tables])
        let fixture = try Fixture(server, engine: engine, safeMode: .confirmWrites)
        try await fixture.start()
        fixture.workspace.useDatabase("staging")
        try await until { fixture.workspace.link.database == "staging" && !fixture.workspace.isChangingDatabase }
        let query = try await fixture.query(isNewTab ? "DELETE FROM orders" : "SELECT 1")
        if !isNewTab {
            try await fixture.run(query)
            query.text = "DELETE FROM orders"
            await server.dropSessions()
        }
        let sent = server.calls(.execute)
        let confirm: @MainActor () async throws -> Void = {
            query.runAll()
            try await until { query.confirmation != nil }
            #expect(query.confirmation?.database == "staging")
            query.confirm()
            try await query.settled()
        }
        server.state.withLock { $0.databases["staging"] = nil }
        try await confirm()
        #expect(server.calls(.execute) == sent)
        #expect(!query.isInAnotherDatabase)
        server.state.withLock { [tables] in $0.databases["staging"] = tables }
        try await confirm()
        #expect(server.executed.last == Executed(text: "DELETE FROM orders", limit: 500, database: "staging"))
        #expect(server.calls(.execute) == sent + 1)
    }

    @Test func aStatementConfirmedForAnotherDatabaseIsNotSent() async throws {
        let server = FakeServer(tables, others: ["analytics": tables])
        let fixture = try Fixture(server, safeMode: .confirmWrites)
        let query = try await fixture.query("DELETE FROM orders")
        query.runAll()
        try await until { query.confirmation != nil }
        try await query.link.useDatabase("analytics")
        query.confirm()
        try await query.settled()
        #expect(query.selectedResult?.outcome == .failed(Failure("This was for the database “shop”, and the session is in “analytics” now. Nothing was sent.")))
        #expect(server.calls(.execute) == 0)
        await settle()
        #expect(try await fixture.history.page().entries.isEmpty)
    }

    /// PostgreSQL closes the session that could not change of database.
    @Test func aWindowWithoutItsDatabaseOpensAnotherSession() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        let link = SessionLink(config: ConnectionConfig(name: "Shop", engine: .postgres, hosts: [HostPort(host: "localhost", port: 5432)], database: "shop"), provider: server, database: "analytics")
        var lost: [String] = []
        link.onLostDatabase = { lost.append($0) }
        server.state.withLock { $0.databases["analytics"] = nil }
        server.dropsAfterFailedChange()
        try await link.connect()
        #expect(link.database == "shop" && lost == ["analytics"])
        #expect(server.calls(.open) == 2)
    }

    @Test func choosingTheDatabaseOfTheWindowBringsTheQueriesBack() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        let fixture = try Fixture(server, engine: .mysql)
        let query = try await fixture.query("USE analytics")
        try await fixture.run(query)
        #expect(query.isInAnotherDatabase)
        fixture.workspace.useDatabase("shop")
        try await until { !query.isInAnotherDatabase }
        #expect(fixture.workspace.tabs.count == 1)
    }

    // MARK: Editing the connection

    @Test func aFailedConnectionOffersItsSettings() async throws {
        let server = FakeServer(tables)
        server.fail(.open, .authentication("Password authentication failed for user “app”."))
        let fixture = try Fixture(server)
        fixture.workspace.start()
        try await until { fixture.workspace.catalog.objects.failure != nil }
        guard case .failed(let failure) = fixture.workspace.link.status else { throw Failure("It should have failed.") }
        #expect(failure.isAboutLogin)
        fixture.workspace.editConnection?()
        #expect(fixture.edited == [fixture.workspace.id])
        // Without a place for them there is no button.
        let services = WorkspaceServices(provider: server, settings: fixture.settings, history: fixture.history, savedQueries: fixture.savedQueries, drafts: fixture.drafts)
        #expect(WorkspaceModel(connection: fixture.workspace.connection, services: services).editConnection == nil)
    }

    @Test func theUsualPortIsNotInTheNameOfTheServer() {
        func name(_ engine: Engine, _ port: Int, usesSRV: Bool = false) -> String {
            var connection = ConnectionConfig(name: "", engine: engine, hosts: [HostPort(host: "db.example.com", port: port)])
            connection.usesSRV = usesSRV
            return connection.placeName
        }
        #expect(name(.postgres, 5432) == "db.example.com")
        #expect(name(.postgres, 6432) == "db.example.com:6432")
        #expect(name(.mongodb, 1, usesSRV: true) == "db.example.com")
    }

    @Test func theHistoryDoesNotNameTheServers() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        let query = try await fixture.query("SELECT 1")
        server.fail(.execute, .outcomeUnknown("Lost connection of user app to db.example.com:5432."), .server(ServerError(message: "relation \"db.example.com\" does not exist")),
                    .server(ServerError(message: "SELECT command denied to user 'app'@'10.1.2.3' for table 'salaries'", code: "1142")))
        for _ in 0..<3 { try await fixture.run(query) }
        #expect(Set(try await fixture.recorded(3).map(\.errorMessage)) == [
            "Lost connection of user <user> to <server>.", "relation \"db.example.com\" does not exist", "SELECT command denied to user '<user>' for table 'salaries' (1142)",
        ])
    }

    @Test func aNewNameKeepsTheSessionAndAReadOnlyModeDropsIt() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        #expect(table.isEditable)
        var connection = fixture.workspace.connection
        connection.name = "Shop EU"
        connection.environment = .production
        fixture.workspace.update(connection)
        #expect(fixture.workspace.connection.environment == .production)
        #expect(server.calls(.open) == 1)
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        #expect(table.editBlocker == .safeMode)
        #expect(table.content.columns.allSatisfy { !$0.isEditable })
        try await until { server.calls(.open) == 2 }
        #expect(server.purposes.last == .interactive(readOnly: true))
    }

    @Test func aNewPasswordKeepsTheTablesOpen() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        var connection = fixture.workspace.connection
        connection.password = "rotated"
        fixture.workspace.update(connection)
        #expect(fixture.workspace.context.prompt == nil)
        #expect(table.unsavedChangeCount == 1)
        try await until { server.calls(.open) == 2 }
    }

    @Test func changesForOneServerNeverReachAnother() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        fixture.edit { table.addRow() }
        var connection = fixture.workspace.connection
        connection.name = "Shop EU"
        connection.hosts = [HostPort(host: "eu.example.com", port: 5432)]
        connection.password = "eu-password"
        fixture.workspace.update(connection)
        #expect(fixture.workspace.context.prompt?.reason == .changeConnection)
        // Without an answer, the window stays where the changes belong.
        #expect(fixture.workspace.connection.primaryHost?.host == "db.example.com")
        #expect(fixture.workspace.connection.name == "Shop EU")
        // Nor does the old server receive the new password.
        #expect(fixture.workspace.connection.password != connection.password)
        #expect(server.calls(.open) == 1)
        fixture.workspace.context.prompt?.discard()
        #expect(fixture.workspace.tabs.isEmpty)
        #expect(fixture.workspace.connection == connection)
        try await until { server.calls(.open) == 2 }
    }

    @Test func closingTheWindowEndsTheSession() async throws {
        let server = FakeServer(tables)
        let fixture = try Fixture(server)
        try await fixture.open()
        fixture.workspace.close()
        let session = try #require(server.state.withLock { $0.sessions.first })
        #expect(await session.isClosedSoon)
        #expect(fixture.workspace.tabs.isEmpty)
    }

    // MARK: Commands

    @Test func aCommandDoesNotRunWhileACellHasAnInvalidValue() async throws {
        let fixture = try Fixture(FakeServer(tables))
        try await fixture.open("users")
        try await fixture.open("orders")
        fixture.workspace.context.closeCellEditor = { false }
        fixture.workspace.perform(.previousTab)
        fixture.workspace.perform(.closeTab)
        fixture.workspace.open(fixture.ref("log"), isPreview: true)
        #expect(fixture.workspace.selectedTab?.model.title == "orders")
        #expect(fixture.workspace.tabs.count == 2)
    }

    @Test func anotherPlaceDoesNotTakeTheTextOfAnOpenCell() async throws {
        let server = FakeServer(tables, others: ["analytics": []])
        let fixture = try Fixture(server)
        let table = try await fixture.open()
        let context = fixture.workspace.context
        // The editor closes and leaves its text as a change.
        context.closeCellEditor = {
            fixture.edit { try? table.commit(.text("typed@example.com"), to: GridCell(row: 0, column: 1)) }
            context.hasTextInCellEditor = false
            return true
        }
        context.hasTextInCellEditor = true
        fixture.workspace.useDatabase("analytics")
        #expect(context.prompt?.reason == .changeDatabase && context.prompt?.work.changeCount == 1)
        #expect(fixture.workspace.tabs.count == 1)
        context.prompt = nil
        // With a value that is not valid, the database does not change, and the connection asks.
        context.closeCellEditor = { false }
        context.hasTextInCellEditor = true
        fixture.workspace.useDatabase("analytics")
        #expect(context.prompt == nil && fixture.workspace.link.database == "shop")
        var connection = fixture.workspace.connection
        connection.hosts = [HostPort(host: "eu.example.com", port: 5432)]
        fixture.workspace.update(connection)
        #expect(context.prompt?.reason == .changeConnection && context.prompt?.work.changeCount == 2)
        // Saving cannot take that value.
        #expect(context.prompt?.save == nil)
        #expect(fixture.workspace.connection.primaryHost?.host == "db.example.com")
    }

    @Test func shortcutsAreNotRepeated() {
        let copies = CopyFormat.allCases.map(WorkspaceCommand.copy)
        let commands: [WorkspaceCommand] = [
            .saveChanges, .discardChanges, .export, .addRow, .duplicateRows, .deleteRows, .restoreRows, .filterByValue, .showData, .showStructure, .toggleFilters,
            .newQuery, .reopenQuery, .openQuickly, .switchDatabase, .dump, .restore, .run, .runAll, .previousResult, .nextResult, .saveQueryAs, .toggleInspector, .refresh, .stop, .reconnect, .firstPage, .previousPage, .nextPage, .lastPage, .closeTab, .previousTab, .nextTab,
        ] + copies + (0..<12).map(WorkspaceCommand.selectTab)
        let shortcuts = commands.compactMap(\.shortcut)
        #expect(Set(shortcuts).count == shortcuts.count)
        #expect(WorkspaceCommand.selectTab(9).shortcut == nil)
        #expect(Set(commands.map(\.title)).count == commands.count)
    }
}
