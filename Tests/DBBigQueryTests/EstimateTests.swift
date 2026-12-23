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

    @Test(arguments: [("PRECISE" as String?, 5, QueryEstimate.Scan.atMost(5)), ("UPPER_BOUND", 5, .atMost(5)), ("LOWER_BOUND", 5, .atLeast(5)), ("UNKNOWN", 5, .atLeast(5)), (nil, 5, .atLeast(5)), ("NEW_KIND", 5, .atLeast(5)),
                      ("PRECISE", 0, .unknown), ("UPPER_BOUND", 0, .unknown), ("LOWER_BOUND", 0, .unknown), ("UNKNOWN", 0, .unknown), (nil, 0, .unknown)])
    func costUnknown(_ accuracy: String?, _ bytes: Int, _ scan: QueryEstimate.Scan) async throws {
        let estimate = try await estimate(Statement(bytes: Int64(bytes), accuracy: accuracy, tables: ["acme.sales.orders"]))
        #expect(estimate.scan == scan)
        if case .atMost = scan { #expect(estimate.cost != nil) } else { #expect(estimate.cost == nil) }
        // Nothing to read is not the same as nobody knowing it.
        let isDoubt = bytes == 0 && !["PRECISE", "UPPER_BOUND"].contains(accuracy)
        #expect(estimate.warnings.map(\.message) == (isDoubt ? ["BigQuery does not say how much this reads."] : []))
    }

    @Test func nothingToReadIsNotADoubt() async throws {
        #expect(try await estimate(Statement(bytes: 0, accuracy: nil)).warnings.isEmpty)
        // The number that BigQuery gave counts for the limit.
        #expect(try await estimate(Statement(bytes: 900 << 30, accuracy: "UNKNOWN", tables: ["acme.sales.orders"])).warnings.count == 1)
    }

    /// The trial worked, and what failed is the look at what the statement reaches: nobody knows what it costs, and not only how much it reads (BQ-2).
    @Test(arguments: [(403, "rateLimitExceeded"), (503, "backendError"), (403, "quotaExceeded"), (429, "somethingNew")])
    func aLookThatFailsIsADoubt(_ status: Int, _ reason: String) async throws {
        let desk = try Desk { state in
            state.statements["X"] = Statement(bytes: 900 << 30, tables: ["acme.sales.orders"], views: ["acme.sales.v"])
            state.tables = ["acme.sales.v": view("SELECT AI.GENERATE(name) FROM `acme.sales.orders`"), "acme.sales.orders": table()]
            state.interruptions = [{ call, _ in call.path.hasSuffix("tables/v") ? FakeBigQuery.error(status, reason, "Exceeded rate limits") : nil }]
        }
        let estimate = try await desk.connect(person, limit: 1 << 40).estimate("X")
        #expect(estimate.scan == .atMost(900 << 30) && estimate.cost == nil && estimate.warnings.count == 1 && estimate.warnings[0].severity == .caution)
        #expect(estimate.warnings[0].message.contains("“acme.sales.v” could not be checked, because BigQuery did not answer: Exceeded rate limits"))
        // Nobody asks an agent, so there it is a failure.
        #expect(await failure { try await desk.connect(agent, limit: 1 << 40).estimate("X") }?.reason == reason)
        #expect(desk.server.jobIDs.isEmpty)
    }

    /// One is enough, and it does not wait for hundreds of answers that will not come.
    @Test func theFirstLookThatFailsIsTheLast() async throws {
        let desk = try Desk { state in
            state.statements["X"] = Statement(tables: (0..<150).map { "acme.sales.t\($0)" })
            state.interruptions = [{ call, _ in call.path.contains("/tables/") ? FakeBigQuery.error(503, "backendError", "Try later") : nil }]
        }
        let session = try await desk.connect(person)
        #expect(try await session.estimate("X").warnings.count == 1)
        #expect(desk.server.calls.count { $0.path.contains("/tables/") } < 20)
    }

    /// The answer about the region is not the one about the statement.
    @Test func aSecondTrialThatFailsIsNotARefusal() async throws {
        let isFirst = Counter()
        let desk = try Desk { state in
            state.interruptions = [{ call, _ in
                guard call.isTrial else { return nil }
                return isFirst.next() == 1 ? FakeBigQuery.error(404, "notFound", "Not found: Table acme:sales.orders") : FakeBigQuery.error(503, "backendError", "Try later")
            }]
        }
        #expect(await failure { try await desk.connect(person).estimate("X") }?.reason == "backendError")
    }

    /// What it reads costs as in a query, and a model costs more than what it reads.
    @Test func whatIsMadeFromAQuery() async throws {
        let copy = try await estimate(Statement(type: "CREATE_TABLE_AS_SELECT", bytes: 1 << 30, tables: ["acme.sales.orders"]), person)
        #expect(copy.cost != nil && copy.warnings.isEmpty)
        let model = try await estimate(Statement(type: "CREATE_TABLE_AS_SELECT", bytes: 1 << 20, tables: ["acme.sales.orders"], views: ["acme.sales.v"]), person) {
            $0.tables["acme.sales.v"] = view("SELECT AI.GENERATE('x')")
        }
        #expect(model.cost == nil && model.warnings.map(\.severity) == [.caution])
        #expect(try await estimate(Statement(type: "CREATE_MODEL", bytes: 1 << 20, tables: ["acme.sales.orders"]), person).warnings.map(\.severity) == [.caution])
        for type in ["CREATE_TABLE", "CREATE_VIEW", "DROP_TABLE"] {
            #expect(try await estimate(Statement(type: type, bytes: 0, views: ["acme.sales.v"]), person) { $0.tables["acme.sales.v"] = view("SELECT AI.GENERATE('x')") }.warnings.allSatisfy { $0.severity == .info })
        }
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
