import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

/// The tree and the search of the keys (KV-1, KV-3).
@MainActor
struct KeyBrowserTests {
    private func many(_ count: Int) -> FakeServer { .keys(Dictionary(uniqueKeysWithValues: (0..<count).map { ("item:\($0)", .text("\($0)")) })) }

    // MARK: Tree

    private func outline(_ nodes: [KeyTree.Node], level: Int = 0) -> [String] {
        nodes.flatMap { ["\(String(repeating: "  ", count: level))\($0.title)\($0.key == nil ? " (\($0.keyCount))" : "")"] + outline($0.children, level: level + 1) }
    }
    private func tree(_ names: String...) -> [String] { outline(KeyTree(names.map { LoadedKey(KeyInfo(name: $0, rawKey: Data($0.utf8), type: .string)) }).roots) }

    @Test func namesAreGroupedByColon() {
        #expect(tree("user:2:cart", "user:10:cart", "user:10:profile", "motd", "user:2:profile", "User") == ["motd", "User", "user (4)", "  2 (2)", "    cart", "    profile", "  10 (2)", "    cart", "    profile"])
    }

    @Test func aGroupWithOneElementIsNotAnotherLevel() {
        #expect(tree("config:web:maintenance") == ["config:web:maintenance"])
        #expect(tree("app:v2:a", "app:v2:b") == ["app:v2 (2)", "  a", "  b"])
        #expect(tree("a:1", "a:2:x") == ["a (2)", "  1", "  2:x"])
    }

    @Test func strangeNamesAreKeysToo() {
        #expect(tree("", ":", "a", "a:", "a:b") == ["", ":", "a", "a (2)", "  ", "  b"])
        let deep = String(repeating: "x:", count: 20_000)
        #expect(tree(deep + "1", deep + "2").count == 3)
    }

    @Test func aKeyAndAGroupCanHaveTheSameName() {
        let tree = KeyTree(["user", "user:1", "user:2"].map { LoadedKey(KeyInfo(name: $0, rawKey: Data($0.utf8), type: .string)) })
        #expect(Set(tree.roots.map(\.id)) == [.key(Data("user".utf8)), .group("user")])
        #expect(tree.groups == ["user"])
    }

    @Test func aHundredThousandNamesTakeLittle() async {
        let keys = (0..<100_000).map { LoadedKey(KeyInfo(name: "app:\($0 % 40):item:\($0)", rawKey: Data("\($0)".utf8), type: .string)) }
        let start = ContinuousClock.now
        let tree = await KeyTree.build(from: keys)
        #expect(tree.roots.first?.keyCount == 100_000)
        #expect(ContinuousClock.now - start < .seconds(8))
    }

    // MARK: Pages

    @Test func theFirstPageIsLoadedAtTheStartAndSaysHowManyThereAre() async throws {
        let server = many(2_500)
        let fixture = try await Fixture.keys(server)
        let keys = fixture.keys
        #expect(keys.count == 1_000)
        #expect(!keys.isComplete)
        #expect(keys.total == 2_500)
        #expect(keys.summary == "\(1_000.formatted()) of \(2_500.formatted()) keys")
        #expect(server.scans == [FakeScan(pattern: nil, cursor: nil, limit: 1_000)])
        #expect(server.calls(.execute) == 1)
    }

    @Test func moreKeysAreAddedToTheOnesOnScreen() async throws {
        let fixture = try await Fixture.keys(many(2_500))
        fixture.keys.loadMore()
        #expect(fixture.keys.tree != nil)
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 2_000)
        fixture.keys.loadAll()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 2_500)
        #expect(fixture.keys.isComplete)
        #expect(!fixture.keys.canLoadMore)
        #expect(fixture.keys.summary == "\(2_500.formatted()) keys")
    }

    @Test func refreshingLoadsAsManyAsThereWere() async throws {
        let fixture = try await Fixture.keys(many(2_500))
        fixture.keys.loadMore()
        try await until { !fixture.keys.isLoading }
        fixture.server.setKey("item:0", nil)
        fixture.keys.reload()
        #expect(fixture.keys.count == 2_000)
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 2_000)
        #expect(fixture.keys.key(Data("item:0".utf8)) == nil)
    }

    @Test func aKeyThatComesTwiceIsShownOnce() async throws {
        let server = many(1_500)
        let fixture = try await Fixture.keys(server)
        // The keys move, and the second page starts with some of the first.
        for name in ["item:0", "item:1", "item:10"] { server.setKey(name, nil) }
        for name in ["a:1", "a:2", "a:3", "a:4", "a:5"] { server.setKey(name, .text("")) }
        fixture.keys.loadMore()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 1_500)
    }

    @Test func stoppingKeepsWhatWasFoundAndCanGoOn() async throws {
        let server = many(3_000)
        let fixture = try await Fixture.keys(server)
        let gate = server.hold(.scanKeys)
        fixture.keys.loadMore()
        try await until { server.calls(.scanKeys) == 2 }
        fixture.keys.stop()
        #expect(!fixture.keys.isLoading)
        gate.open()
        await settle()
        #expect(fixture.keys.count == 1_000)
        fixture.keys.loadMore()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 2_000)
    }

    @Test func aFailureInTheMiddleKeepsTheKeys() async throws {
        let server = many(3_000)
        let fixture = try await Fixture.keys(server)
        server.fail(.scanKeys, .server(ServerError(message: "LOADING the dataset in memory", code: "LOADING")))
        fixture.keys.loadMore()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.failure?.message == "LOADING the dataset in memory (LOADING)")
        #expect(fixture.keys.count == 1_000)
        fixture.keys.loadMore()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.failure == nil)
        #expect(fixture.keys.count == 2_000)
    }

    // MARK: Search

    @Test func aTextFindsTheNamesThatContainItAndAPatternIsSentAsItIs() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.search("cart")
        #expect(fixture.server.scans.last?.pattern == "*cart*")
        #expect(fixture.keys.count == 6)
        #expect(fixture.keys.summary == "6 matches")
        try await fixture.search("user:1?:*")
        #expect(fixture.server.scans.last?.pattern == "user:1?:*")
        #expect(fixture.keys.count == 5)
        // Few results are open from the start.
        #expect(fixture.keys.expandedGroups.contains("user"))
    }

    @Test func theSearchGoesOnThroughEmptyPages() async throws {
        let server = many(9_000)
        server.setKey("zebra", .text("found"))
        let fixture = try await Fixture.keys(server)
        try await fixture.search("zeb*")
        #expect(fixture.keys.count == 1)
        #expect(fixture.keys.isComplete)
        #expect(server.scans.count > 5)
    }

    @Test func nothingIsAskedUntilReturn() async throws {
        let fixture = try await Fixture.keys()
        fixture.keys.text = "user"
        await settle()
        #expect(fixture.server.scans.count == 1)
        #expect(fixture.keys.isSearchPending)
        fixture.keys.runSearch()
        #expect(!fixture.keys.isSearchPending)
        try await until { !fixture.keys.isLoading }
        // Clearing the field goes back to all the keys by itself.
        fixture.keys.text = ""
        try await until { !fixture.keys.isLoading }
        #expect(fixture.server.scans.last?.pattern == nil)
        #expect(fixture.keys.isComplete)
    }

    @Test func anExactNameOpensItsKeyAndGoesFirst() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.search("user:3:profile")
        #expect(fixture.workspace.selectedTab?.key?.key.name == "user:3:profile")
        #expect(fixture.workspace.selectedTab?.isPreview == true)
        #expect(fixture.keys.count == 1)
    }

    @Test func aRefreshDoesNotOpenTheKeyOfAnOldSearch() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.search("config:maintenance")
        #expect(fixture.workspace.selectedTab?.key?.title == "config:maintenance")
        _ = try await fixture.query("GET a")
        let front = fixture.workspace.selectedTabID, scans = fixture.server.scans.count
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.scans.count == scans + 1 && !fixture.keys.isLoading }
        #expect(fixture.workspace.selectedTabID == front)
        #expect(fixture.keys.count == 1)
        // The user asks for it again.
        fixture.keys.runSearch()
        try await until { !fixture.keys.isLoading }
        #expect(fixture.workspace.selectedTab?.key?.title == "config:maintenance")
    }

    @Test func theNamesKeepTheirPlace() {
        func columns(_ width: CGFloat, _ hasTypes: Bool = true) -> [Bool] { [KeyColumns(width: width, hasTypes: hasTypes)].flatMap { [$0.showsExpiry, $0.showsSize] } }
        #expect(columns(240) == [false, false])
        #expect(columns(320) == [true, false])
        #expect(columns(400) == [true, true])
        // Memcached has no types to show.
        #expect(columns(300, false) == [true, false] && columns(300) == [false, false])
        #expect(KeyType.stream.shortTag.count <= 4 && KeyType.sortedSet.shortTag == "ZSET")
    }

    @Test func aGroupCanBeSearchedWhole() async throws {
        let fixture = try await Fixture.keys()
        fixture.keys.search(in: "a*[b")
        #expect(fixture.keys.search == #"a\*\[b:*"#)
        try await until { !fixture.keys.isLoading }
        fixture.keys.search(in: "user:4")
        try await until { !fixture.keys.isLoading }
        #expect(fixture.keys.count == 2)
    }

    @Test func anOldSearchNeverReplacesANewerOne() async throws {
        let fixture = try await Fixture.keys()
        let slow = fixture.server.hold(.scanKeys)
        fixture.keys.text = "user:*"
        fixture.keys.runSearch()
        try await until { fixture.server.calls(.scanKeys) == 2 }
        try await fixture.search("session:*")
        slow.open()
        await settle()
        #expect(fixture.keys.count == 30)
        #expect(fixture.keys.search == "session:*")
    }

    // MARK: Memcached

    @Test func withoutAListOnlyExactNamesAreFound() async throws {
        let server = FakeServer.keys(["product:1": .text("{}", attributes: ["flags": "2", "cas": "7"])], allowsListing: false)
        let fixture = try await Fixture.keys(server, engine: .memcached)
        #expect(fixture.keys.isListingRefused)
        #expect(fixture.keys.count == 0)
        #expect(fixture.keys.failure == nil)
        try await fixture.search("product:1")
        #expect(fixture.keys.count == 1)
        #expect(fixture.keys.summary == "Exact match")
        #expect(fixture.workspace.selectedTab?.key?.title == "product:1")
        try await fixture.search("product:2")
        #expect(fixture.keys.count == 0)
        // Not even a name that the server cannot have is a failure.
        try await fixture.search("two words")
        #expect(fixture.keys.failure == nil)
    }

    @Test func theTotalOfMemcachedComesFromItsStatistics() async throws {
        let server = many(1_200)
        server.answer("stats", ResultSet(columns: [ResultColumn(name: "name"), ResultColumn(name: "value")], rows: [[.text("pid"), .int(1)], [.text("curr_items"), .int(1_234)]]))
        let fixture = try await Fixture.keys(server, engine: .memcached)
        #expect(fixture.keys.total == 1_234)
    }

    // MARK: The window

    @Test func anotherDatabaseHasOtherKeys() async throws {
        let fixture = try await Fixture.keys()
        fixture.server.setKey("other", .text("1"), in: "3")
        try await fixture.openKey("motd")
        try await fixture.search("user")
        fixture.workspace.useDatabase("3")
        try await until { !fixture.keys.isLoading && fixture.keys.tree != nil && fixture.workspace.link.database == "3" }
        #expect(fixture.keys.text.isEmpty)
        #expect(fixture.keys.tree?.roots.map(\.title) == ["other"])
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func aFailedConnectionCanBeTriedAgain() async throws {
        let server = FakeServer.shopKeys()
        server.fail(.open, .connection("Connection refused."))
        let fixture = try await Fixture.keys(server)
        #expect(fixture.keys.tree == nil)
        #expect(fixture.keys.failure?.message == "Connection refused.")
        fixture.workspace.reconnect()
        try await until { fixture.keys.tree != nil }
        #expect(fixture.keys.failure == nil)
    }

    @Test func refreshingAKeyDoesNotReadTheListAgain() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.openKey("motd")
        fixture.workspace.perform(.refresh)
        await settle()
        #expect(fixture.server.scans.count == 1)
        fixture.workspace.perform(.closeTab)
        fixture.workspace.perform(.refresh)
        try await until { fixture.server.scans.count == 2 }
    }
}
