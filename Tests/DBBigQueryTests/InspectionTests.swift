import DBCore
@testable import DBBigQuery
import Testing

/// BQ-4: what a query reaches through views and functions, which neither its type nor its token stops.
@Suite("BigQuery: what a query reaches", .timeLimit(.minutes(1))) struct InspectionTests {
    private static let query = "SELECT * FROM sales.v"

    private func refusal(_ purpose: SessionPurpose = agent, _ text: String = query, _ statement: Statement = Statement(), configure: (inout FakeBigQuery.State) -> Void) async throws -> String {
        let desk = try Desk { state in
            state.statements[text] = statement
            configure(&state)
        }
        let session = try await desk.connect(purpose)
        let message = await message { try await session.execute(text, options: ExecuteOptions()) }
        #expect((message == "no error") == !desk.server.jobIDs.isEmpty)
        return message
    }

    @Test func plainTablesAndViewsRun() async throws {
        #expect(try await refusal(agent, Self.query, Statement(tables: ["acme.sales.orders", "acme.region-us.INFORMATION_SCHEMA.JOBS", "acme.sales.events_*"], views: ["acme.sales.v"])) { state in
            state.tables = ["acme.sales.orders": table(), "acme.sales.v": view("SELECT o.id, UPPER(name) FROM `acme.sales.orders` AS o, o.items WHERE EXTRACT(YEAR FROM o.day) = 2026")]
            // BigQuery says this instead of “not found” to accounts that see little.
            state.forbidden = ["acme.o.items", "acme.o.day"]
        } == "no error")
    }

    @Test(arguments: [agent, agentThatWrites, SessionPurpose.interactive(readOnly: true)])
    func viewsAreRead(_ purpose: SessionPurpose) async throws {
        let bad = view("SELECT AI.GENERATE(name) FROM `acme.sales.orders`")
        // The list of views, the list of tables, and neither of them.
        for statement in [Statement(views: ["acme.sales.v"]), Statement(tables: ["acme.sales.v"]), Statement()] {
            #expect(try await refusal(purpose, Self.query, statement) { $0.tables = ["acme.sales.v": bad, "acme.sales.orders": table()] }.contains("The view “acme.sales.v” calls AI.GENERATE()"))
        }
        // A view of a view, in another project.
        #expect(try await refusal(purpose) { state in
            state.tables = ["acme.sales.v": view("SELECT * FROM `other.b.w`"), "other.b.w": view("SELECT * FROM EXTERNAL_QUERY('c', 'x')")]
        }.contains("“other.b.w” calls EXTERNAL_QUERY()"))
    }

    @Test(arguments: [
        (view("SELECT 1", legacy: true), "legacy SQL"), (table("VIEW"), "cannot read its query"), (view("SELECT 'a"), "different ways"),
        (table("MATERIALIZED_VIEW", #""materializedView":{"query":"SELECT AI.IF('x')"}"#), "AI.IF()"),
        (view("SELECT * FROM VECTOR_SEARCH(TABLE sales.docs, 'v', TABLE sales.questions)"), "VECTOR_SEARCH()"),
        (table("VIEW", #""view":{"query":"SELECT 1"}"#), "legacy SQL"),
    ])
    func viewsThatCannotBeTrusted(_ resource: String, _ reason: String) async throws {
        #expect(try await refusal { $0.tables = ["acme.sales.v": resource] }.contains(reason))
    }

    @Test func whatCannotBeReadIsRefused() async throws {
        #expect(try await refusal { $0.forbidden = ["acme.sales.v"] }.contains("cannot read its definition"))
        #expect(try await refusal(agent, Self.query, Statement(tables: ["acme.sales.gone"])) { $0.tables = ["acme.sales.v": table()] }.contains("does not find it"))
        #expect(try await refusal(agent, Self.query, Statement(routines: ["acme.lib.f"])) { state in
            state.tables = ["acme.sales.v": table()]
            state.forbidden = ["acme.lib.f"]
        }.contains("“acme.lib.f” could not be checked"))
    }

    @Test(arguments: [
        (routine("", type: "SCALAR_FUNCTION", #""remoteFunctionOptions":{"endpoint":"https://x.run.app","connection":"c"}"#), "remote function"),
        (routine("def f(): pass", language: "PYTHON"), "runs Python"), (routine("def f(): pass", language: "PYTHON", #""externalRuntimeOptions":{"runtimeConnection":"c"}"#), "runs Python"),
        (routine("SELECT AI.GENERATE(x)", type: "TABLE_VALUED_FUNCTION"), "AI.GENERATE()"), (routine("BEGIN END", type: "PROCEDURE"), "procedure"), (routine("x", language: "SCALA"), "SCALA"),
        (#"{"routineType":"SCALAR_FUNCTION","language":"SQL"}"#, "cannot read its code"), (routine("lib.g(x)"), "remote function"),
    ])
    func functionsAreRead(_ resource: String, _ reason: String) async throws {
        let text = "SELECT lib.f(name) FROM sales.orders", remote = routine("", #""remoteFunctionOptions":{"endpoint":"https://x.run.app"}"#)
        // BigQuery lists it, or only the text says it.
        for statement in [Statement(routines: ["acme.lib.f"]), Statement()] {
            #expect(try await refusal(agent, text, statement) { state in
                state.tables = ["acme.sales.orders": table()]
                state.routines = ["acme.lib.f": resource, "acme.lib.g": remote]
            }.contains(reason))
        }
    }

    @Test func harmlessFunctionsRun() async throws {
        let text = "SELECT lib.f(name), lib.js(name), NET.HOST(name), ML.NORMALIZER([1.0], 2), SAFE.PARSE_DATE('%Y', name) FROM sales.orders"
        #expect(try await refusal(agent, text, Statement(routines: ["acme.lib.f", "acme.lib.js"])) { state in
            state.tables = ["acme.sales.orders": table()]
            state.routines = ["acme.lib.f": routine("CONCAT(x, 'a')"), "acme.lib.js": routine("return x", language: "JAVASCRIPT")]
        } == "no error")
    }

    /// `a` names itself, and a view with a thousand others keeps nobody busy.
    @Test func itAlwaysEnds() async throws {
        #expect(try await refusal { $0.tables = ["acme.sales.v": view("SELECT * FROM `acme.sales.v`, `acme.sales.w`"), "acme.sales.w": view("SELECT * FROM `acme.sales.v`")] } == "no error")
        let many = (0..<1000).map { "`acme.sales.t\($0)`" }.joined(separator: ", ")
        #expect(try await refusal { $0.tables = ["acme.sales.v": view("SELECT * FROM \(many)")] }.contains("too many to check"))
    }

    @Test func aChangeOfRowsIsReadToo() async throws {
        let text = "UPDATE sales.orders SET name = lib.f(name) WHERE TRUE", statement = Statement(type: "UPDATE", routines: ["acme.lib.f"], affected: 1)
        #expect(try await refusal(agentThatWrites, text, statement) { state in
            state.tables = ["acme.sales.orders": table()]
            state.routines = ["acme.lib.f": routine("", #""remoteFunctionOptions":{}"#)]
        }.contains("remote function"))
    }

    // MARK: Names that are not the usual ones

    /// The projects of a domain have dots in their name.
    @Test(arguments: [agent, agentThatWrites, SessionPurpose.interactive(readOnly: true)])
    func projectsWithADomain(_ purpose: SessionPurpose) async throws {
        let direct = "SELECT * FROM `example.com:old.sales.v`", call = "SELECT `example.com:old.lib.f`(1)", bad = view("SELECT AI.GENERATE(name) FROM `example.com:old.sales.orders`")
        // The trial says nothing of the view, as nobody confirmed that it does.
        for (text, tables) in [(direct, [:]), (Self.query, ["acme.sales.v": view(direct)])] {
            #expect(try await refusal(purpose, text) { $0.tables = tables.merging(["example.com:old.sales.v": bad]) { $1 } }.contains("The view “example.com:old.sales.v” calls AI.GENERATE()"))
        }
        #expect(try await refusal(purpose, call) { $0.routines = ["example.com:old.lib.f": routine("", #""remoteFunctionOptions":{}"#)] }.contains("“example.com:old.lib.f” is a remote function"))
        #expect(try await refusal(purpose, direct) { $0.tables = ["example.com:old.sales.v": view("SELECT 1")] } == "no error")
    }

    @Test func namesThatCannotBeLookedAt() async throws {
        for text in ["SELECT * FROM `acme.catalog.space.t`", "SELECT acme.catalog.space.f(1)", "SELECT * FROM `example.com:old`.v"] {
            #expect(try await refusal(agent, text) { _ in }.contains("cannot check, because it has other parts"))
            #expect(try await refusal { $0.tables = ["acme.sales.v": view(text)] }.contains("The view “acme.sales.v” uses “"))
        }
        // An alias does not hide one, and the other way to write a column works.
        #expect(try await refusal(agent, "SELECT * FROM acme.catalog.space.t, (SELECT 1 AS acme)") { _ in }.contains("write UNNEST(acme.catalog.space.t)"))
        let orders: @Sendable (inout FakeBigQuery.State) -> Void = { $0.tables["acme.sales.orders"] = table() }
        #expect(try await refusal(agent, "SELECT * FROM sales.orders AS o, UNNEST(o.a.b.c)", configure: orders) == "no error")
        #expect(try await refusal { $0.tables = ["acme.sales.orders": table(), "acme.sales.v": view("SELECT * FROM `acme.sales.orders` AS o, o.a.b.c")] } == "no error")
        #expect(try await refusal(agent, "SELECT * FROM `acme.region-us.INFORMATION_SCHEMA.JOBS` AS j, j.referenced_tables") { _ in } == "no error")
        // The user can run it, and hears that nobody looked.
        let desk = try Desk { $0.statements["SELECT * FROM `acme.catalog.space.t`"] = Statement() }
        let estimate = try await desk.connect().estimate("SELECT * FROM `acme.catalog.space.t`")
        #expect(estimate.cost == nil && estimate.warnings.count == 1)
    }

    // MARK: Regions

    /// With global queries on, BigQuery runs these and bills a copy between regions.
    @Test(arguments: [agent, agentThatWrites, SessionPurpose.interactive(readOnly: true)])
    func dataOfAnotherRegionIsNotCopied(_ purpose: SessionPurpose) async throws {
        let far = table("TABLE", #""location":"asia-northeast1""#), near = table("TABLE", #""location":"us""#), reason = "is in asia-northeast1 and the statement would run in US"
        #expect(try await refusal(purpose, Self.query, Statement(tables: ["acme.sales.v", "acme.far.t"])) { $0.tables = ["acme.sales.v": near, "acme.far.t": far] }.contains("“acme.far.t” \(reason)"))
        // BigQuery does not list them all, and a view reaches one too.
        #expect(try await refusal(purpose, "SELECT * FROM acme.far.t") { $0.tables = ["acme.far.t": far] }.contains(reason))
        #expect(try await refusal(purpose) { $0.tables = ["acme.sales.v": view("SELECT * FROM `acme.far.t`"), "acme.far.t": far] }.contains(reason))
        // Only its dataset says where these are.
        let many = Statement(tables: ["acme.far.events_*"])
        #expect(try await refusal(purpose, "SELECT * FROM `acme.far.events_*`", many) { $0.datasets["acme.far"] = "asia-northeast1" }.contains("“acme.far.*” \(reason)"))
        #expect(try await refusal(purpose, "SELECT * FROM `acme.far.events_*`", many) { ($0.datasets["acme.far"], $0.forbidden) = ("US", ["acme.far"]) } == "no error")
        #expect(try await refusal(purpose, Self.query, Statement(tables: ["acme.sales.v"])) { $0.tables = ["acme.sales.v": near] } == "no error")
    }

    /// `sales.v` can be of the project that pays or of the other one, and only one of them is in the statement.
    @Test func aNameOfTwoProjectsIsNotAnotherRegion() async throws {
        let desk = try Desk { state in
            state.statements[Self.query] = Statement(tables: ["acme.sales.v"])
            state.tables = ["acme.sales.v": table("TABLE", #""location":"US""#), "payer.sales.v": table("TABLE", #""location":"EU""#)]
        }
        #expect(try await desk.connect(agent, BigQueryProject(project: "acme", dataset: "sales", billingProject: "payer")).execute(Self.query, options: ExecuteOptions()).count == 1)
    }

    @Test func theUserHearsAboutTheRegions() async throws {
        let desk = try Desk { state in
            state.statements["X"] = Statement(tables: ["acme.sales.a", "acme.far.t", "acme.far.u"])
            state.tables = ["acme.sales.a": table("TABLE", #""location":"US""#), "acme.far.t": table("TABLE", #""location":"EU""#), "acme.far.u": table("TABLE", #""location":"EU""#)]
        }
        let session = try await desk.connect(), estimate = try await session.estimate("X"), warning = estimate.warnings.first
        #expect(estimate.scan == .unknown && estimate.cost == nil && estimate.warnings.count == 1 && warning?.severity == .caution)
        #expect(warning?.message.hasSuffix("is in EU and the statement would run in US, so BigQuery could copy the data to that region and charge for it.") == true)
        #expect(try await session.execute("X", options: ExecuteOptions()).count == 1)
    }
}
