import DBCore
import DBDesign
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// History, saved queries and drafts (QRY-4).
@MainActor
struct QueryStoreTests {
    private func fixture(folder: TemporaryFolder = TemporaryFolder(), id: UUID = UUID()) throws -> Fixture { try Fixture(FakeServer([.users(), .log()]), folder: folder, id: id) }

    // MARK: History

    @Test func everythingThatRunsIsInTheHistoryWithoutSecrets() async throws {
        let fixture = try fixture()
        fixture.workspace.context.history.load()
        try await until { fixture.workspace.context.history.entries.value != nil }
        let query = try await fixture.query("SELECT * FROM users; ALTER USER app PASSWORD 'hunter2-secret'; SELECT * FROM nope")
        try await fixture.run(query)
        let stored = try await fixture.recorded(3)
        #expect(stored.map(\.status) == [.failed, .succeeded, .succeeded])
        #expect(stored.map(\.rowCount) == [nil, 3, 12])
        #expect(stored[2].duration == 0.023)
        #expect(stored[0].errorMessage == "relation \"nope\" does not exist (42P01)")
        #expect(stored.allSatisfy { $0.origin == .user && $0.database == "shop" && $0.connectionID == fixture.workspace.id })
        // The list on screen has what the store kept, not what the user wrote.
        let list = fixture.workspace.context.history
        try await until { list.entries.value?.count == 3 }
        #expect(list.entries.value == stored)
        #expect(!stored.contains { $0.statement.contains("hunter2") })
        #expect(query.text.contains("hunter2"))
    }

    @Test func aStatementOfTheHistoryOpensInAPreview() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1; SELECT 2")
        try await fixture.run(query)
        let entries = try await fixture.recorded(2)
        fixture.workspace.open(entries[0], isPreview: true)
        #expect(fixture.workspace.selectedTab?.query?.text == "SELECT 2")
        #expect(fixture.workspace.tabs.map(\.model.title) == ["Query 1", "Query 2"])
        fixture.workspace.open(entries[1], isPreview: true)
        #expect(fixture.workspace.tabs.map(\.model.title) == ["Query 1", "Query 2"])
        let preview = try #require(fixture.workspace.selectedTab)
        #expect(preview.isPreview && preview.query?.text == "SELECT 1")
        // Nothing runs by itself, and an edit keeps the tab.
        #expect(fixture.server.calls(.execute) == 2)
        preview.query?.text += " + 1"
        #expect(!preview.isPreview && preview.query?.historyID == nil)
    }

    @Test func insertsAtTheCursor() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("-- start\n\n-- end")
        query.selection = 9..<9
        fixture.workspace.insert(HistoryEntry(connectionID: nil, connectionName: "Shop", engine: .postgres, origin: .user, statement: "SELECT 1", status: .succeeded))
        #expect(query.text == "-- start\nSELECT 1\n-- end")
        #expect(query.selection == 17..<17)
    }

    @Test func aStatementWithPartsRemovedMustBeCompletedFirst() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("ALTER USER app PASSWORD 'hunter2-secret'")
        try await fixture.run(query)
        let entry = try #require(try await fixture.recorded().first)
        #expect(!entry.isStatementComplete)
        fixture.workspace.open(entry)
        let reopened = try #require(fixture.workspace.selectedTab?.query)
        #expect(reopened.isCut && !fixture.workspace.canPerform(.run))
        reopened.runAll()
        await settle()
        #expect(fixture.server.calls(.execute) == 1)
        reopened.text = "SELECT 1"
        #expect(!reopened.isCut && fixture.workspace.canPerform(.run))
    }

    @Test func theHistoryIsSearchedAndReadInPages() async throws {
        let fixture = try fixture()
        for index in 0..<(HistoryList.pageSize + 5) {
            try await fixture.history.record(HistoryEntry(connectionID: fixture.workspace.id, connectionName: "Shop", engine: .postgres, origin: index == 0 ? .agent : .user,
                                                          statement: "SELECT \(index) FROM \(index % 2 == 0 ? "users" : "orders")", status: .succeeded))
        }
        try await fixture.history.record(HistoryEntry(connectionID: UUID(), connectionName: "Other", engine: .postgres, origin: .user, statement: "SELECT other", status: .succeeded))
        let list = HistoryList(store: fixture.history, connectionID: fixture.workspace.id)
        list.load()
        try await until { !list.entries.isLoading }
        #expect(list.entries.value?.count == HistoryList.pageSize && list.hasMore)
        list.loadMore()
        try await until { !list.entries.isLoading }
        #expect(list.entries.value?.count == HistoryList.pageSize + 5 && !list.hasMore)
        #expect(list.entries.value?.last?.origin == .agent)
        list.search = "204 users"
        try await until { !list.entries.isLoading }
        #expect(list.entries.value?.map(\.statement) == ["SELECT 204 FROM users"])
        let id = try #require(list.entries.value?.first?.id)
        list.delete(id)
        #expect(list.entries.value == [])
        list.search = ""
        try await until { !list.entries.isLoading }
        list.clear()
        try await until { list.entries.value == [] }
        #expect(try await fixture.history.page().entries.map(\.statement) == ["SELECT other"])
    }

    @Test func theHistoryIsGroupedByDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func entry(_ hours: Double) -> HistoryEntry {
            HistoryEntry(date: Date(timeIntervalSince1970: 1_700_000_000 - hours * 3600), connectionID: nil, connectionName: "", engine: nil, origin: .user, statement: "", status: .succeeded)
        }
        // 22:13, 21:13 and 22:13 of the day before.
        let days = HistoryDay.days(of: [entry(0), entry(1), entry(24)], calendar: calendar)
        #expect(days.map(\.entries.count) == [2, 1])
        #expect(HistoryDay(id: .now, entries: []).title() == "Today")
    }

    // MARK: Saved queries

    /// Presses ⌘S and answers the question for the name.
    private func save(_ fixture: Fixture, as name: String) async throws {
        fixture.workspace.perform(.saveChanges)
        let naming = try #require(fixture.workspace.context.naming)
        naming.name = name
        naming.submit()
        try await until { fixture.workspace.context.naming == nil }
    }

    @Test func savesUpdatesAndRenames() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT * FROM users")
        #expect(fixture.workspace.title(of: .saveChanges) == "Save query…")
        fixture.workspace.perform(.saveChanges)
        #expect(fixture.workspace.context.naming?.name == "SELECT users")
        #expect(!fixture.workspace.canPerform(.newQuery))
        fixture.workspace.context.naming?.cancel()
        try await save(fixture, as: "  All users ")
        #expect(query.title == "All users")
        #expect(!fixture.workspace.canPerform(.saveChanges))
        query.text = "SELECT id FROM users"
        #expect(fixture.workspace.title(of: .saveChanges) == "Save query")
        fixture.workspace.perform(.saveChanges)
        try await until { query.savedQuery?.text == "SELECT id FROM users" }
        #expect(fixture.workspace.context.naming == nil)
        fixture.workspace.rename(try #require(query.savedQuery))
        fixture.workspace.context.naming?.name = "Ids"
        fixture.workspace.context.naming?.submit()
        try await until { query.title == "Ids" }
        let stored = try await fixture.savedQueries.queries(for: fixture.workspace.id, engine: .postgres)
        #expect(stored.map(\.name) == ["Ids"] && stored.map(\.text) == ["SELECT id FROM users"])
    }

    @Test func aNameIsNeededAndMustBeFree() async throws {
        let fixture = try fixture()
        _ = try await fixture.query("SELECT 1")
        try await save(fixture, as: "Report")
        _ = try await fixture.query("SELECT 2")
        fixture.workspace.perform(.saveChanges)
        let naming = try #require(fixture.workspace.context.naming)
        naming.name = " "
        naming.submit()
        try await until { naming.failure == Failure("Enter a name.") }
        naming.name = " "
        #expect(naming.failure != nil)
        naming.name = "report"
        #expect(naming.failure == nil)
        naming.submit()
        try await until { naming.failure == Failure("There is already a query called “Report”.") }
        #expect(fixture.workspace.context.naming === naming)
    }

    @Test func saveAsMakesACopy() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1")
        try await save(fixture, as: "One")
        fixture.workspace.perform(.saveQueryAs)
        #expect(fixture.workspace.context.naming?.name == "One copy")
        fixture.workspace.context.naming?.submit()
        try await until { query.title == "One copy" }
        #expect(fixture.workspace.context.queries.queries.value?.map(\.name) == ["One", "One copy"])
    }

    @Test func aSavedQueryOpensOnceAndSurvivesItsDeletion() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1")
        try await save(fixture, as: "One")
        let saved = try #require(query.savedQuery)
        try await fixture.open("users")
        fixture.workspace.open(saved, isPreview: true)
        #expect(fixture.workspace.tabs.count == 2)
        #expect(fixture.workspace.selectedTab?.query === query)
        fixture.workspace.delete(saved)
        try await until { query.savedID == nil }
        #expect(query.title == "Query 1" && query.text == "SELECT 1")
        #expect(try await fixture.savedQueries.queries(for: fixture.workspace.id, engine: .postgres).isEmpty)
    }

    // MARK: Drafts

    private func file(_ fixture: Fixture) -> String { fixture.folder.url.appending(path: "drafts/\(fixture.workspace.id.uuidString).json").path(percentEncoded: false) }
    private func permissions(_ path: String) throws -> Int { try #require(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) }

    @Test func theTextOfTheTabsComesBackWithTheWindow() async throws {
        let folder = TemporaryFolder(), id = UUID()
        let first = try fixture(folder: folder, id: id)
        _ = try await first.query("SELECT 'a password: hunter2'")
        let second = try await first.query("SELECT 2")
        second.selection = 7..<8
        _ = try await first.query("SELECT 3")
        _ = try await first.query("  ")
        try await first.open("users")
        first.workspace.perform(.selectTab(1))
        first.workspace.close()
        #expect(try permissions(file(first)) == 0o600)
        #expect(try permissions(folder.url.appending(path: "drafts").path(percentEncoded: false)) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "drafts").path(percentEncoded: false)).count == 1)

        let again = try fixture(folder: folder, id: id)
        again.workspace.start()
        #expect(again.workspace.tabs.compactMap { $0.query?.text } == ["SELECT 'a password: hunter2'", "SELECT 2", "SELECT 3"])
        #expect(again.workspace.selectedTab?.query?.selection == 7..<8)
        #expect(again.workspace.tabs.allSatisfy { !$0.isPreview })
        // Nothing runs because it came back.
        try await until { !again.workspace.catalog.objects.isLoading }
        #expect(again.server.calls(.execute) == 0)
        // Another connection has its own.
        let other = try fixture(folder: folder)
        other.workspace.start()
        #expect(other.workspace.tabs.isEmpty)
    }

    @Test func aDraftIsStoredWhileTheUserWrites() async throws {
        let fixture = try fixture()
        let query = try await fixture.query("SELECT 1")
        try await until { (try? fixture.drafts.drafts(for: fixture.workspace.id))?.map(\.text) == ["SELECT 1"] }
        query.text = "SELECT 12"
        try await until { (try? fixture.drafts.drafts(for: fixture.workspace.id))?.map(\.text) == ["SELECT 12"] }
        fixture.workspace.perform(.closeTab)
        try await until { !FileManager.default.fileExists(atPath: file(fixture)) }
    }

    @Test func closingBeforeStartingKeepsTheOldDrafts() async throws {
        let folder = TemporaryFolder(), id = UUID()
        let first = try fixture(folder: folder, id: id)
        _ = try await first.query("SELECT 1")
        first.workspace.close()
        let second = try fixture(folder: folder, id: id)
        second.workspace.newQuery(text: "SELECT 2")
        second.workspace.close()
        #expect(try second.drafts.drafts(for: id).map(\.text) == ["SELECT 1"])
    }

    @Test func aSavedQueryKeepsItsLinkInTheDraft() async throws {
        let folder = TemporaryFolder(), id = UUID()
        let first = try fixture(folder: folder, id: id)
        let query = try await first.query("SELECT 1")
        try await save(first, as: "One")
        query.text = "SELECT 1 + 1"
        first.workspace.close()
        let again = try fixture(folder: folder, id: id)
        again.workspace.start()
        try await until { again.workspace.selectedTab?.model.title == "One" }
        #expect(again.workspace.selectedTab?.query?.text == "SELECT 1 + 1")
        #expect(again.workspace.canPerform(.saveChanges))
    }

    @Test func anOlderWriteNeverReplacesANewerOne() throws {
        let folder = TemporaryFolder(), id = UUID()
        let store = DraftStore(folder: folder.url)
        let (old, new) = (store.nextRevision(), store.nextRevision())
        try store.save([QueryDraft(text: "new")], for: id, revision: new)
        try store.save([QueryDraft(text: "old")], for: id, revision: old)
        #expect(try store.drafts(for: id) == [QueryDraft(text: "new")])
        store.delete(connectionID: id)
        #expect(try store.drafts(for: id) == [])
    }

    @Test func aFileThatCannotBeReadIsNeverReplaced() throws {
        for text in ["", "{", #"{"version":1}"#, #"{"version":1,"drafts":[{"text":7}]}"#, #"{"version":2,"drafts":[]}"#] {
            let folder = TemporaryFolder(), id = UUID()
            let store = DraftStore(folder: folder.url)
            let file = folder.url.appending(path: "\(id.uuidString).json")
            func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false)).sorted() }
            try Data(text.utf8).write(to: file)
            #expect(throws: DraftStore.Unreadable.self) { try store.drafts(for: id) }
            // Nothing to store is no reason to touch it.
            try store.save([], for: id, revision: store.nextRevision())
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
            #expect(try files() == [file.lastPathComponent])
            try store.save([QueryDraft(text: "SELECT 1")], for: id, revision: store.nextRevision())
            #expect(try store.drafts(for: id).map(\.text) == ["SELECT 1"])
            let aside = try #require(try files().first { $0.contains("unreadable") })
            #expect(try String(contentsOf: folder.url.appending(path: aside), encoding: .utf8) == text)
            // From now on it is a file like any other.
            try store.save([], for: id, revision: store.nextRevision())
            #expect(try files() == [aside])
            store.delete(connectionID: id)
            #expect(try files() == [])
        }
    }

    @Test func aWindowSaysThatItsQueriesCouldNotBeReadAndKeepsTheirFile() async throws {
        let folder = TemporaryFolder(), id = UUID()
        let drafts = folder.url.appending(path: "drafts")
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        let file = drafts.appending(path: "\(id.uuidString).json")
        try Data(#"{"version":2,"queries":["SELECT 1"]}"#.utf8).write(to: file)
        let fixture = try fixture(folder: folder, id: id)
        try await fixture.start()
        #expect(fixture.workspace.failure?.message == "The queries that were open could not be read")
        fixture.workspace.close()
        #expect(try String(contentsOf: file, encoding: .utf8).contains("SELECT 1"))
    }

    @Test func positionsOutOfTheTextAreCorrected() throws {
        let folder = TemporaryFolder(), id = UUID()
        let store = DraftStore(folder: folder.url)
        let file = folder.url.appending(path: "\(id.uuidString).json")
        try Data(#"{"version":1,"drafts":[{"text":"a","cursor":-5,"selectionLength":99,"isCut":false,"isSelected":true}]}"#.utf8).write(to: file)
        let fixture = try fixture()
        let query = QueryTabModel(number: 1, draft: try #require(store.drafts(for: id).first), context: fixture.workspace.context)
        #expect(query.selection == 0..<1)
    }

    @Test func aLinkInThePlaceOfTheFileIsNotFollowed() throws {
        let folder = TemporaryFolder(), id = UUID()
        let store = DraftStore(folder: folder.url)
        let target = folder.url.appending(path: "target")
        try Data("untouched".utf8).write(to: target)
        let link = folder.url.appending(path: "\(id.uuidString).json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: DraftStore.Unreadable.self) { try store.drafts(for: id) }
        try store.save([QueryDraft(text: "SELECT 1")], for: id, revision: store.nextRevision())
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
        #expect(try store.drafts(for: id).map(\.text) == ["SELECT 1"])
    }

    @Test func aClosedQueryCanBeOpenedAgain() async throws {
        let fixture = try fixture()
        #expect(!fixture.workspace.canPerform(.reopenQuery))
        let query = try await fixture.query("SELECT 1")
        query.selection = 3..<3
        _ = try await fixture.query(" ")
        fixture.workspace.closeTabs(Set(fixture.workspace.tabs.map(\.id)))
        fixture.workspace.perform(.reopenQuery)
        #expect(fixture.workspace.selectedTab?.query?.text == "SELECT 1")
        #expect(fixture.workspace.selectedTab?.query?.selection == 3..<3)
        #expect(!fixture.workspace.canPerform(.reopenQuery))
    }
}
