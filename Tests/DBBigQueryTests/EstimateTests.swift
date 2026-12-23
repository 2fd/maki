import DBCore
@testable import DBBigQuery
import Foundation
import Testing

/// BQ-2: what the approval panel shows.
@Suite("BigQuery: estimates", .timeLimit(.minutes(1))) struct EstimateTests {
    private func estimate(_ statement: Statement, _ purpose: SessionPurpose = agent, _ place: BigQueryProject = Desk.place, limit: Int64? = nil,
                          _ configure: (inout FakeBigQuery.State) -> Void = { _ in }) async throws -> QueryEstimate {
        let desk = try Desk { state in
            state.statements["X"] = statement
            state.tables = ["acme.sales.orders": table(), "acme.sales.items": table()]
            configure(&state)
        }
        defer { #expect(desk.server.jobIDs.isEmpty) }
        return try await desk.connect(purpose, place, limit: limit).estimate("X")
    }

    @Test func whatItCosts() async throws {
        let estimate = try await estimate(Statement(bytes: 1 << 40, tables: ["acme.sales.orders"]), limit: 2 << 40)
        #expect(estimate == QueryEstimate(scan: .atMost(1 << 40), cost: .init(amount: 6.25), billingProject: "acme", region: "US", kind: .read, statementType: "SELECT"))
        // Each table costs 10 MiB at least.
        let small = try await self.estimate(Statement(bytes: 1, tables: ["acme.sales.orders", "acme.sales.items"]))
        #expect(small.scan == .atMost(1) && small.cost?.amount == Decimal(20 << 20) * 6.25 / Decimal(1 << 40))
    }

    @Test(arguments: [("PRECISE" as String?, 5, QueryEstimate.Scan.atMost(5)), ("UPPER_BOUND", 5, .atMost(5)), ("LOWER_BOUND", 5, .atLeast(5)), ("UNKNOWN", 5, .unknown), (nil, 5, .unknown), ("PRECISE", 0, .unknown), ("LOWER_BOUND", 0, .unknown)])
    func costUnknown(_ accuracy: String?, _ bytes: Int, _ scan: QueryEstimate.Scan) async throws {
        let estimate = try await estimate(Statement(bytes: Int64(bytes), accuracy: accuracy, tables: ["acme.sales.orders"]))
        #expect(estimate.scan == scan)
        if case .atMost = scan { #expect(estimate.cost != nil) } else { #expect(estimate.cost == nil) }
    }

    @Test func whoPaysAndWhere() async throws {
        let place = BigQueryProject(project: "acme", dataset: "sales", location: "EU", billingProject: "payer")
        let estimate = try await estimate(Statement(bytes: 1 << 30, tables: ["acme.sales.orders"]), agent, place)
        // The app only knows the price of one region.
        #expect(estimate.billingProject == "payer" && estimate.region == "EU" && estimate.cost == nil)
        #expect(estimate.warnings == [StatementWarning(severity: .info, message: "This app does not know the price of EU. In the United States it would be less than $0.01.")])
        #expect(try await self.estimate(Statement(location: "asia-east1"), person, BigQueryProject(project: "acme")).region == "asia-east1")
    }

    @Test func warnings() async throws {
        #expect(try await estimate(Statement(bytes: 5 << 30)).warnings.map(\.message) == ["It can read more than the limit of this connection, which is 1 GiB. BigQuery refuses it then."])
        let outside = try await estimate(Statement(tables: ["acme.sales.sheet"])) { $0.tables["acme.sales.sheet"] = table("EXTERNAL") }
        #expect(outside.cost == nil && outside.warnings.first?.message.contains("not in BigQuery") == true)
        let script = try await estimate(Statement(type: "SCRIPT"), person)
        #expect(script.cost == nil && script.kind == .unknown && script.warnings.count == 1)
        // The user can run it, and hears everything that it does.
        let remote = try await estimate(Statement(views: ["acme.sales.v"], routines: ["acme.lib.f"]), person) { state in
            state.routines["acme.lib.f"] = routine("", #""remoteFunctionOptions":{}"#)
            state.tables["acme.sales.v"] = view("SELECT AI.GENERATE('x')")
        }
        #expect(remote.cost == nil && remote.warnings.count == 2 && remote.warnings.allSatisfy { $0.severity == .caution })
    }

    @Test(arguments: [("SELECT", StatementKind.read), ("INSERT", .write), ("TRUNCATE_TABLE", .write), ("LOAD_DATA", .write), ("CREATE_TABLE_AS_SELECT", .schemaChange), ("DROP_VIEW", .schemaChange),
                      ("UNDROP_SCHEMA", .schemaChange), ("GRANT_ON_TABLE", .administration), ("EXPORT_DATA", .administration), ("SCRIPT", .unknown), ("ASSERT", .unknown), ("NEW", .unknown)])
    func kinds(_ type: String, _ kind: StatementKind) async throws {
        let estimate = try await estimate(Statement(type: type), person)
        #expect(estimate.kind == kind && estimate.statementType == type)
    }

    @Test func mistakesHaveTheirPlace() async throws {
        let failure = Statement.Failure(reason: "invalidQuery", message: #"Syntax error: Unexpected identifier "FRO" at [2:11]"#)
        let desk = try Desk { $0.statements["SELECT '🦆',\n\tx FRO t"] = Statement(refusal: failure) }
        guard case .server(let error) = await DBBigQueryTests.failure({ try await desk.connect(agent).estimate("SELECT '🦆',\n\tx FRO t") }) else { Issue.record("no mistake"); return }
        #expect(error.code == "invalidQuery" && error.position == 16)
    }

    @Test(arguments: [("SELEC 1", "at [1:1]", 0), ("SELECT 1 FRO", "at [1:10]", 9), ("a\r\nb c", "at [2:3]", 5), ("\tab", "at [1:10]", 2), ("a", "at [9:1]", nil), ("a", "at [1:99]", 1), ("a", "nothing", nil), ("🦆 b", "at [1:3]", 3)])
    func positions(_ text: String, _ message: String, _ position: Int?) { #expect(StatementPosition.offset(in: text, message: message) == position) }

    @Test func aNameWithoutProject() async throws {
        let desk = try Desk { $0.statements["X"] = Statement(refusal: .init(status: 404, reason: "notFound", message: "Not found: Table payer:sales.orders")) }
        #expect(await message { try await desk.connect(agent, BigQueryProject(project: "acme", billingProject: "payer")).estimate("X") }.contains("`acme.dataset.table`"))
    }
}
