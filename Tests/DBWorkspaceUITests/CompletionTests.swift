import DBCore
import DBDesign
import DBLanguage
import Foundation
import Testing
@testable import DBWorkspaceUI

@MainActor
struct CompletionTests {
    private static let odd = FakeTable(structure: ObjectStructure(ref: ObjectRef(schema: "public", name: "Order Items"), columns: [
        ColumnInfo(name: "id", typeName: "bigint", kind: .integer), ColumnInfo(name: "order", typeName: "bigint", kind: .integer), ColumnInfo(name: "unitPrice", typeName: "numeric", kind: .decimal),
    ]), rows: [])

    private func fixture(_ engine: Engine = .postgres) async throws -> Fixture {
        var tables = [FakeTable.users(), .log(), .view(), Self.odd]
        if engine != .postgres { for index in tables.indices { tables[index].structure.ref.schema = nil } }
        if engine == .mongodb {
            tables[0].structure.ref.kind = .collection
            tables[1].structure.ref = ObjectRef(name: "app-log", kind: .collection)
        } else {
            var audit = FakeTable.log()
            audit.structure.ref = ObjectRef(schema: "audit", name: "events")
            tables.append(audit)
        }
        let fixture = try Fixture(FakeServer(tables), engine: engine)
        try await fixture.start()
        return fixture
    }

    /// The suggestions at the `|`.
    private func list(_ text: String, _ fixture: Fixture, usesCatalog: Bool = true) async -> EditorCompletionList? {
        let cursor = (text as NSString).range(of: "|").location
        let completions = QueryCompletions(catalog: fixture.workspace.catalog, language: QueryLanguage(engine: fixture.workspace.connection.engine), usesCatalog: usesCatalog)
        return await completions.list(in: text.replacing("|", with: ""), at: cursor)
    }

    private func labels(_ text: String, _ fixture: Fixture, usesCatalog: Bool = true) async -> [String] { await list(text, fixture, usesCatalog: usesCatalog)?.items.map(\.label) ?? [] }
    private func first(_ text: String, _ fixture: Fixture) async -> EditorCompletion? { await list(text, fixture)?.items.first }

    // MARK: SQL

    @Test func offersWhatFitsInEachPlace() async throws {
        let fixture = try await fixture()
        #expect(await first("SEL|", fixture)?.insertion == "SELECT")
        #expect(await first("SELECT * FROM us|", fixture) == EditorCompletion("users", kind: .table))
        #expect(await first("SELECT * FROM act|", fixture) == EditorCompletion("active_users", detail: "view", kind: .view))
        #expect(await first("SELECT em| FROM users", fixture) == EditorCompletion("email", detail: "varchar(255)", kind: .column))
        #expect(await first("SELECT * FROM users WHERE is_|", fixture)?.label == "is_active")
        #expect(await first("UPDATE users SET ro|", fixture)?.label == "role")
        #expect(await first("INSERT INTO users (bal|", fixture)?.label == "balance")
        #expect(await first("SELECT coal|", fixture)?.kind == .function)
        #expect(await first("SELECT * FROM users ORDER BY created_at DE|", fixture)?.insertion == "DESC")
        #expect(await first("WITH recent AS (SELECT 1) SELECT * FROM rec|", fixture)?.label == "recent")
    }

    @Test func anAliasHasNoSuggestions() async throws {
        let fixture = try await fixture()
        for text in ["SELECT * FROM users u|", "SELECT * FROM users AS us|", "SELECT count(*) AS tot|", "SELECT * FROM users JOIN log l|", "SELECT * FROM \"Order Items\" o|", "SELECT * FROM (SELECT 1) s|", "UPDATE users u|"] {
            #expect(await list(text, fixture) == nil, "\(text)")
        }
        #expect(await first("SELECT * FROM users whe|", fixture)?.insertion == "where")
        #expect(await first("SELECT * FROM users u LEFT jo|", fixture)?.insertion == "join")
        #expect(await first("SELECT * FROM users u JOIN lo|", fixture)?.label == "log")
        #expect(await first("SELECT * FROM users, lo|", fixture)?.label == "log")
        #expect(await first("CREATE TABLE copy AS SEL|", fixture)?.insertion == "SELECT")
        #expect(await first("INSERT INTO log VAL|", fixture)?.insertion == "VALUES")
        #expect(await labels("SELECT * FROM users |", fixture).contains("WHERE"))
    }

    @Test func theListReplacesTheWholeWord() async throws {
        let fixture = try await fixture()
        #expect(await list("SELECT * FROM users WHERE em|", fixture)?.range == 26..<28)
        #expect(await list("SELECT * FROM users WHERE |", fixture)?.range == 26..<26)
    }

    @Test func afterADotThereAreOnlyItsColumns() async throws {
        let fixture = try await fixture()
        #expect(await labels("SELECT u.| FROM users u", fixture) == FakeTable.userColumns.map(\.name))
        #expect(await labels("SELECT users.id|", fixture).first == "id")
        #expect(await labels("SELECT * FROM public.lo|", fixture) == ["log"])
        #expect(await labels("SELECT nothing.| FROM users", fixture) == [])
    }

    @Test func otherSchemasAreReadOnce() async throws {
        let fixture = try await fixture()
        let before = fixture.server.calls(.listObjects)
        #expect(await labels("SELECT * FROM audit.|", fixture) == ["events"])
        #expect(await labels("SELECT * FROM audit.ev|", fixture) == ["events"])
        #expect(await labels("SELECT e.| FROM audit.events e", fixture) == ["message", "level"])
        #expect(fixture.server.calls(.listObjects) == before + 1)
        #expect(fixture.server.calls(.describe) == 1)
    }

    @Test func columnsAreAskedOnceEvenIfTheyCannotBeRead() async throws {
        let fixture = try await fixture()
        fixture.server.fail(.describe, .server(ServerError(message: "permission denied", code: "42501")))
        for _ in 0..<3 { #expect(await labels("SELECT u.| FROM users u", fixture) == []) }
        #expect(fixture.server.calls(.describe) == 1)
        fixture.workspace.catalog.reload()
        try await until { !fixture.workspace.catalog.objects.isLoading }
        #expect(await labels("SELECT u.| FROM users u", fixture).count == 9)
    }

    @Test func aNameInTwoTablesSaysWhichOne() async throws {
        let fixture = try await fixture()
        let items = await list("SELECT id| FROM users u JOIN active_users a ON u.id = a.id", fixture)?.items.filter { $0.label == "id" }
        #expect(items?.map(\.insertion) == ["u.id", "a.id"])
        #expect(items?.first?.detail == "bigint · u")
    }

    @Test func namesThatNeedQuotesGetThem() async throws {
        let fixture = try await fixture()
        #expect(await first("SELECT * FROM order|", fixture)?.insertion == "\"Order Items\"")
        #expect(await list("SELECT i.| FROM \"Order Items\" i", fixture)?.items.map(\.insertion) == ["id", "\"order\"", "\"unitPrice\""])
        let quoted = await list("SELECT * FROM \"us|", fixture)
        #expect(quoted?.items.first?.insertion == "\"users\"")
        #expect(quoted?.range == 14..<17)
        #expect(quoted?.items.contains { $0.kind == .keyword } == false)
        let mysql = try await self.fixture(.mysql)
        #expect(await list("SELECT i.| FROM `Order Items` i", mysql)?.items.map(\.insertion) == ["id", "`order`", "unitPrice"])
    }

    @Test func keywordsFollowTheCaseOfTheUser() async throws {
        let fixture = try await fixture()
        #expect(await first("sel|", fixture)?.insertion == "select")
        #expect(await first("Sel|", fixture)?.insertion == "SELECT")
    }

    @Test(arguments: ["SELECT 'us|'", "-- us|", "/* us| */", "SELECT 12|"]) func textsAndNumbersHaveNoSuggestions(_ text: String) async throws {
        #expect(await list(text, try await fixture()) == nil)
    }

    @Test func aTabInAnotherDatabaseDoesNotUseTheseNames() async throws {
        let fixture = try await fixture()
        #expect(await !labels("SELECT * FROM us|", fixture, usesCatalog: false).contains("users"))
        #expect(await labels("SELECT u.| FROM users u", fixture, usesCatalog: false).isEmpty)
        #expect(await labels("SEL|", fixture, usesCatalog: false).first == "SELECT")
    }

    @Test func suggestionsNeverOpenASession() async throws {
        let fixture = try await fixture()
        fixture.workspace.link.disconnect()
        #expect(await labels("SELECT u.| FROM users u", fixture).isEmpty)
        #expect(fixture.server.calls(.open) == 1)
    }

    @Test func aLargeCatalogIsFast() async throws {
        let fixture = try Fixture(FakeServer((0..<5_000).map { FakeTable(structure: ObjectStructure(ref: ObjectRef(schema: "public", name: "table_\($0)"), columns: []), rows: []) }))
        try await fixture.start()
        let start = ContinuousClock.now
        #expect(await labels("SELECT * FROM table_4999|", fixture).first == "table_4999")
        #expect(.now - start < .seconds(2))
    }

    // MARK: Others

    @Test func redisOffersCommandsAtTheStartOfALine() async throws {
        let fixture = try await fixture(.redis)
        #expect(await first("HGETA|", fixture)?.insertion == "HGETALL")
        #expect(await first("GET a\n  hget|", fixture)?.insertion == "hget")
        #expect(await list("GET us|", fixture) == nil)
        let memcached = try await self.fixture(.memcached)
        #expect(await first("sta|", memcached)?.insertion == "stats")
    }

    @Test func mongoOffersCollectionsMethodsAndFields() async throws {
        let fixture = try await fixture(.mongodb)
        #expect(await first("db.us|", fixture)?.label == "users")
        #expect(await list("db.|", fixture)?.items.contains(EditorCompletion("app-log", insertion: "getCollection(\"app-log\")", detail: "collection", kind: .table)) == true)
        #expect(await first("db.users.fi|", fixture)?.label == "find")
        #expect(await !labels("db.users.|", fixture).contains("sort"))
        #expect(await first("db.users.find({})\n  .so|", fixture)?.label == "sort")
        #expect(await first("db.users.find({ em|", fixture) == EditorCompletion("email", detail: "varchar(255)", kind: .column))
        #expect(await first("db.users.find({ email: { $re|", fixture)?.label == "$regex")
        #expect(await first("db.users.aggregate([{ \"$mat|", fixture)?.label == "$match")
        #expect(await first("db.users.findOne({ _id: Obj|", fixture)?.label == "ObjectId")
        #expect(await list("db.users.find({ email: \"us|", fixture) == nil)
    }
}
