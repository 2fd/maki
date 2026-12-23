import DBCore
@testable import DBBigQuery
import DBNet
import Foundation
import Testing

@Suite("BigQuery: catalog", .timeLimit(.minutes(1))) struct CatalogTests {
    private static let empty = BigQueryProject(project: "acme")

    @Test func connecting() async throws {
        let desk = try Desk { $0.datasets = ["acme.sales": "EU"] }
        let session = try await desk.connect()
        #expect(session.engine == .bigquery && session.purpose == person)
        #expect(await session.serverInfo.product == "BigQuery")
        #expect(await session.currentDatabase == nil)
        #expect(await session.listDatabases().isEmpty)
        #expect(await failure { try await session.useDatabase("x") } != nil)
        try await session.ping()
        // Nothing costs money, and nothing is a job.
        #expect(desk.server.calls.allSatisfy { $0.method == "GET" } && desk.server.jobIDs.isEmpty)

        #expect(await failure { try await desk.connect(person, BigQueryProject(project: "acme", dataset: "nope")) }?.reason == "notFound")
        #expect(await message { try await BigQueryDriver.connect(config: ConnectionConfig(name: "s", engine: .bigquery, service: .bigQuery(Desk.place)), purpose: agent, connectTimeout: .seconds(1)) }.contains("service account"))
    }

    /// Nobody waits for ever, and no secret is in the error.
    @Test func connectingFails() async throws {
        let desk = try Desk { $0.interruptions = [{ _, _ in FakeBigQuery.error(403, "accessDenied", "Access Denied: Project acme") }] }
        #expect(await failure { try await desk.connect(person) }?.reason == "accessDenied")
        desk.server.change { $0.interruptions = [{ _, _ in HTTPResponse(status: 407, body: Data("<html>secret</html>".utf8)) }] }
        let text = await message { try await desk.connect(person) }
        #expect(text.contains("proxy") && !text.contains("secret"))
        desk.server.change { ($0.interruptions, $0.granted) = ([], []) }
        let login = await message { try await desk.connect(person) }
        #expect(!login.contains("secret") && login != "no error")
        desk.server.change { $0.granted = [FakeBigQuery.full]; $0.interruptions = [{ _, _ in FakeBigQuery.error(401, "authError", "Invalid Credentials") }] }
        guard case .authentication(let refusal) = await failure({ try await desk.connect(person) }) else { Issue.record("it is about the login"); return }
        #expect(!refusal.contains("ya29"))
    }

    @Test func lists() async throws {
        let desk = try Desk { state in
            state.pageSize = 2
            state.datasets = ["acme.a": "US", "acme.b": "EU", "acme.c": "EU", "other.x": "US"]
            state.tables = ["acme.a.one": table(), "acme.a.two": table("VIEW"), "acme.a.three": table("MATERIALIZED_VIEW"), "acme.b.four": table("EXTERNAL"), "acme.b.five": table("SNAPSHOT"), "acme.c.six": table()]
        }
        let session = try await desk.connect(agent, Self.empty)
        #expect(try await session.listSchemas() == ["a", "b", "c"])
        #expect(try await session.listObjects(schema: "a").map(\.ref) == [ObjectRef(schema: "a", name: "one"), ObjectRef(schema: "a", name: "three", kind: .materializedView), ObjectRef(schema: "a", name: "two", kind: .view)])
        #expect(try await session.listObjects(schema: nil).map(\.ref.qualifiedName) == ["a.one", "a.three", "a.two", "b.five", "b.four", "c.six"])
        #expect(try await session.listObjects(schema: "b").map(\.ref.kind) == [.table, .foreignTable])
        #expect(await failure { try await session.listObjects(schema: "nope") }?.reason == "notFound")
        // One that is closed for this account does not hide the others. Asked by name, it says why.
        desk.server.change { $0.forbidden = ["acme.b"] }
        #expect(try await session.listObjects(schema: nil).count == 4)
        #expect(await failure { try await session.listObjects(schema: "b") }?.reason == "accessDenied")
    }

    /// A listing that never ends.
    @Test func aListWithoutEnd() async throws {
        let desk = try Desk { $0.interruptions = [{ call, _ in call.query["maxResults"] == "1000" ? FakeBigQuery.json(["nextPageToken": "again"]) : nil }] }
        #expect(await message { try await desk.connect().listSchemas() }.contains("too many to list"))
    }

    @Test func structures() async throws {
        let resource = table(fields: #"[{"name":"id","type":"INTEGER","mode":"REQUIRED","description":"the key"},{"name":"day","type":"DATE","defaultValueExpression":"CURRENT_DATE()"},{"name":"tags","type":"STRING","mode":"REPEATED"},{"name":"code","type":"STRING","maxLength":"8"}]"#, #"""
            "timePartitioning":{"type":"DAY","field":"day"},"clustering":{"fields":["code"]},
            "tableConstraints":{"primaryKey":{"columns":["id"]},"foreignKeys":[{"name":"fk","referencedTable":{"projectId":"acme","datasetId":"sales","tableId":"codes"},"columnReferences":[{"referencingColumn":"code","referencedColumn":"id"}]}]}
            """#)
        let desk = try Desk { $0.tables = ["acme.sales.orders": resource, "acme.sales.v": view("SELECT 1 AS n"), "acme.sales.m": table("VIEW")] }
        let session = try await desk.connect(agent)
        let structure = try await session.describe(ObjectRef(name: "orders"))
        #expect(structure.ref == ObjectRef(schema: "sales", name: "orders"))
        #expect(structure.columns.map(\.typeName) == ["INT64", "DATE", "ARRAY<STRING>", "STRING(8)"] && structure.columns.map(\.isNullable) == [false, true, false, true])
        #expect(structure.columns[0].comment == "the key" && structure.columns[1].defaultValue == "CURRENT_DATE()")
        // BigQuery does not enforce keys, so no row can be edited by one (BQ-6).
        #expect(structure.identityColumns.isEmpty && !structure.columns.contains(where: \.isPrimaryKey) && structure.ddl == nil)
        #expect(structure.indexes.map(\.method) == ["partition by day", "cluster", "primary key, not enforced"] && structure.indexes.map(\.columns) == [["day"], ["code"], ["id"]])
        #expect(structure.foreignKeys == [ForeignKeyInfo(name: "fk", columns: ["code"], target: ObjectRef(schema: "sales", name: "codes"), targetColumns: ["id"])])

        let shown = try await session.describe(ObjectRef(schema: "sales", name: "v"))
        #expect(shown.ref.kind == .view && shown.ddl == "CREATE VIEW `acme.sales.v` AS\nSELECT 1 AS n")
        #expect(try await session.describe(ObjectRef(schema: "sales", name: "m")).ddl == nil)
        #expect(desk.server.jobIDs.isEmpty)

        #expect(await failure { try await session.describe(ObjectRef(schema: "sales", name: "nope")) }?.reason == "notFound")
        // Without a default dataset, nobody guesses one.
        #expect(await message { try await desk.connect(agent, Self.empty).describe(ObjectRef(name: "orders")) }.contains("Write the dataset"))
    }

    /// The names of an agent stay in the place of a name.
    @Test(arguments: ["../x", "..", ".", "", "a/../../b", "a?x=1", "a#b", "ñ", "a%2Fb"])
    func names(_ name: String) async throws {
        let desk = try Desk()
        let session = try await desk.connect(agent)
        #expect(await failure { try await session.describe(ObjectRef(schema: "sales", name: name)) } != nil)
        #expect(desk.server.calls.filter { $0.path.contains("/tables/") }.allSatisfy { $0.path == "datasets/sales/tables/\(name)" && $0.query == ["view": "BASIC"] })
    }

    @Test func nothingIsEdited() async throws {
        let session = try await Desk().connect()
        let changes = ChangeSet(object: ObjectRef(schema: "sales", name: "orders"), columns: [], changes: [.delete(identity: ["id": .int(1)])])
        #expect(await message { try await session.preview(changes) }.contains("cannot be edited"))
        #expect(await message { try await session.apply(changes) }.contains("cannot be edited"))
    }
}
