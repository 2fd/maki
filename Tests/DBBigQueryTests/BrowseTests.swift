import DBCore
import struct DBCore.SortOrder
@testable import DBBigQuery
import Synchronization
import Testing

/// BQ-5 and BQ-6: tables are listed for free, and what costs money says it first.
@Suite("BigQuery: browsing", .timeLimit(.minutes(1))) struct BrowseTests {
    private static let orders = ObjectRef(schema: "sales", name: "orders"), report = ObjectRef(schema: "sales", name: "report", kind: .view)
    private static let everything = "SELECT * FROM `acme.sales`.`report` LIMIT 9223372036854775807"
    private static func rows(_ count: Int) -> [String] { (0..<count).map { #"{"f":[{"v":"\#($0)"},{"v":"a"}]}"# } }
    private static let fields = #"[{"name":"id","type":"INTEGER"},{"name":"name","type":"STRING"}]"#

    private func desk(_ configure: (inout FakeBigQuery.State) -> Void = { _ in }) throws -> Desk {
        try Desk { state in
            state.tables = ["acme.sales.orders": table("TABLE", #""numRows":"250","numBytes":"9000""#), "acme.sales.report": view("SELECT * FROM `acme.sales.orders`")]
            state.rows["acme.sales.orders"] = Self.rows(250)
            state.statements[Self.everything] = Statement(tables: ["acme.sales.orders"], views: ["acme.sales.report"], fields: Self.fields, rows: Self.rows(250))
            configure(&state)
        }
    }

    @Test func tablesAreFree() async throws {
        let desk = try desk { $0.pageSize = 40 }
        for purpose in [SessionPurpose.interactive(readOnly: true), person] {
            let session = try await desk.connect(purpose)
            var page = try await session.browse(BrowseRequest(object: Self.orders, limit: 100))
            #expect(page.rows.count == 100 && page.rows[99] == [.int(99), .text("a")] && !page.isTruncated && page.columns.map(\.name) == ["id", "name"])
            page = try await session.browse(BrowseRequest(object: Self.orders, filter: .conditions([FilterCondition(column: "id", value: "1", isEnabled: false)], matchAll: true), offset: 200, limit: 100))
            #expect(page.rows.count == 50 && page.rows[0][0] == .int(200))
            #expect(try await session.count(Self.orders, filter: .none) == RowCount(value: 250, isEstimate: false))
        }
        #expect(desk.server.jobIDs.isEmpty && desk.server.calls.allSatisfy { $0.method == "GET" || $0.isTrial })
        // The rows that arrive now are not in the count of the table yet.
        desk.server.change { $0.tables["acme.sales.orders"] = table("TABLE", #""numRows":"250","streamingBuffer":{"estimatedRows":"7"}"#) }
        #expect(try await desk.connect().count(Self.orders, filter: .none) == RowCount(value: 257, isEstimate: true))
    }

    @Test(arguments: [SessionPurpose.interactive(readOnly: true), person])
    func aViewSaysItsCostFirst(_ purpose: SessionPurpose) async throws {
        let desk = try desk(), session = try await desk.connect(purpose)
        let first = BrowseRequest(object: Self.report, limit: 100), offer = await message { try await session.browse(first) }
        #expect(offer == "A view needs a query, and BigQuery charges for it. It reads 50 MiB at most, less than $0.01 at the on-demand price, billed to “acme”, in US. Nothing ran yet: ask for it again to run it.")
        #expect(desk.server.jobIDs.isEmpty)

        var page = try await session.browse(first)
        #expect(page.rows.count == 100 && page.isTruncated && desk.server.jobIDs.count == 1)
        // The other pages are of the same job, so they are free.
        page = try await session.browse(BrowseRequest(object: Self.report, offset: 200, limit: 100))
        #expect(page.rows.count == 50 && page.rows[0][0] == .int(200) && !page.isTruncated && desk.server.jobIDs.count == 1)
        // The first page again is a refresh.
        _ = try await session.browse(first)
        #expect(desk.server.jobIDs.count == 2)
        // It costs much more than what the user knew.
        desk.server.change { $0.statements[Self.everything]?.bytes = 500 << 20 }
        #expect(await message { try await session.browse(first) }.contains("500 MiB at most"))
        #expect(try await session.browse(first).rows.count == 100)
    }

    /// Some calls wait for the network while another one gets the cost: they started before anybody could see it.
    @Test(arguments: [false, true]) func anOfferIsForWhoSawIt(_ isCount: Bool) async throws {
        let desk = try desk { $0.statements["SELECT COUNT(*) FROM `acme.sales`.`report`"] = Statement(rows: [#"{"f":[{"v":"250"}]}"#]) }
        let session = try await desk.connect(), (arrivals, arrived) = AsyncStream.makeStream(of: Void.self), isOpen = Atomic(false)
        let ask: @Sendable () async throws -> Int = {
            isCount ? try await session.count(Self.report, filter: .none).value : try await session.browse(BrowseRequest(object: Self.report)).rows.count
        }
        desk.server.change { $0.wait = { call in
            guard call.path.hasSuffix("tables/report") else { return }
            arrived.yield()
            while !isOpen.load(ordering: .acquiring) { try? await Task.sleep(for: .milliseconds(1)) }
        } }
        let early = (0..<8).map { _ in Task { await message { try await ask() } } }
        var waiting = arrivals.makeAsyncIterator()
        for _ in early { await waiting.next() }
        desk.server.change { $0.wait = nil }
        #expect(await message { try await ask() }.contains("Nothing ran yet"))
        isOpen.store(true, ordering: .releasing)
        for call in early { #expect(await call.value.contains("Nothing ran yet")) }
        #expect(desk.server.jobIDs.isEmpty)
        #expect(try await ask() == 250)
    }

    /// A page in the middle, when its job is not known.
    @Test func startingInTheMiddle() async throws {
        let desk = try desk(), session = try await desk.connect(), request = BrowseRequest(object: Self.report, offset: 240, limit: 100)
        #expect(await failure { try await session.browse(request) } != nil)
        #expect(try await session.browse(request).rows.map { $0[0] } == (240..<250).map { .int($0) })
        #expect(desk.server.jobIDs.count == 1)
    }

    @Test func filtersAndOrders() async throws {
        let filtered = "SELECT * FROM `acme.sales`.`orders` WHERE `id` = 5 ORDER BY `name` DESC LIMIT 9223372036854775807", counted = "SELECT COUNT(*) FROM `acme.sales`.`orders` WHERE `id` = 5"
        let desk = try desk { state in
            state.statements[filtered] = Statement(bytes: 0, accuracy: "PRECISE", fields: Self.fields, rows: Self.rows(1))
            state.statements[counted] = Statement(accuracy: "LOWER_BOUND", rows: [#"{"f":[{"v":"12"}]}"#])
        }
        let session = try await desk.connect()
        let filter = RowFilter.conditions([FilterCondition(column: "id", value: "5")], matchAll: true)
        let request = BrowseRequest(object: Self.orders, filter: filter, sort: [SortOrder(column: "name", ascending: false)], limit: 100)
        let offer = await message { try await session.browse(request) }
        #expect(offer.contains("A filter needs a query") && offer.contains("does not say how much it reads, cost unknown"))
        #expect(try await session.browse(request).rows.count == 1)
        #expect(await message { try await session.count(Self.orders, filter: filter) }.contains("50 MiB or more, cost unknown"))
        #expect(try await session.count(Self.orders, filter: filter) == RowCount(value: 12, isEstimate: false))
        // The mistake of the user comes back as it is.
        #expect(await failure { try await session.browse(BrowseRequest(object: Self.orders, filter: .conditions([FilterCondition(column: "id", value: "x")], matchAll: true))) } != nil)
    }

    /// The app does not get around its own rules.
    @Test func aViewThatIsNotSafe() async throws {
        let desk = try desk { $0.tables["acme.sales.report"] = view("SELECT AI.GENERATE('x')") }
        let session = try await desk.connect(.interactive(readOnly: true)), request = BrowseRequest(object: Self.report)
        for _ in 0..<3 { #expect(await message { try await session.browse(request) }.contains("AI.GENERATE()")) }
        #expect(desk.server.jobIDs.isEmpty)
        // The user can, and hears it before.
        #expect(await message { try await desk.connect().browse(request) }.contains("AI.GENERATE(), which sends data to a model"))
    }

    /// The yes was for the first offer, and what it said is not true any more.
    @Test func aNewDoubtIsANewOffer() async throws {
        let desk = try desk(), session = try await desk.connect(), request = BrowseRequest(object: Self.report)
        #expect(await message { try await session.browse(request) }.contains("needs a query"))
        desk.server.change { $0.tables["acme.sales.report"] = view("SELECT AI.GENERATE('x')") }
        #expect(await message { try await session.browse(request) }.contains("AI.GENERATE()") && desk.server.jobIDs.isEmpty)
        #expect(await failure { try await session.browse(request) } == nil && desk.server.jobIDs.count == 1)
    }

    /// “At most” and “or more” are not the same offer.
    @Test func anOfferWithoutALimitIsANewOffer() async throws {
        let desk = try desk(), session = try await desk.connect(), request = BrowseRequest(object: Self.report)
        #expect(await message { try await session.browse(request) }.contains("at most"))
        desk.server.change { for name in $0.statements.keys { $0.statements[name]?.accuracy = "UNKNOWN" } }
        #expect(await message { try await session.browse(request) }.contains("or more") && desk.server.jobIDs.isEmpty)
    }

    @Test func agentsSendTheirQueries() async throws {
        let session = try await desk().connect(agent)
        for _ in 0..<3 { #expect(await message { try await session.browse(BrowseRequest(object: Self.report)) }.contains("Send the query itself")) }
        #expect(await failure { try await session.browse(BrowseRequest(object: Self.orders, limit: 0)) } != nil)
    }
}
