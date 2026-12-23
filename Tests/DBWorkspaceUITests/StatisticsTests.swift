import DBCore
import DBDesign
import Foundation
import Testing
@testable import DBWorkspaceUI

/// The statistics of Memcached (KV-3).
@MainActor
struct StatisticsTests {
    private func set(_ rows: [(String, String)]) -> ResultSet { ResultSet(columns: [ResultColumn(name: "name"), ResultColumn(name: "value")], rows: rows.map { [.text($0), .text($1)] }) }

    private func open(_ server: FakeServer) async throws -> (Fixture, StatisticsTabModel) {
        let fixture = try await Fixture.keys(server, engine: .memcached)
        fixture.workspace.perform(.showStatistics)
        guard case .statistics(let model)? = fixture.workspace.selectedTab?.content else { throw Failure("There are no statistics on screen.") }
        try await until { !model.entries.isLoading }
        return (fixture, model)
    }

    @Test func theyAreReadByTopicAndFiltered() async throws {
        let server = FakeServer.keys([:])
        server.answer("stats", set([("curr_items", "12"), ("get_hits", "3"), ("get_misses", "1"), ("version", "1.6")]))
        server.answer("stats settings", set([("maxbytes", "67108864"), ("maxconns", "1024")]))
        let (fixture, model) = try await open(server)
        #expect(model.entries.value?.count == 4)
        #expect(model.summary?.figures.map(\.name) == ["Items", "Hit rate"])
        model.filter = "GET"
        #expect(model.shownEntries.map(\.name) == ["get_hits", "get_misses"])
        model.topic = .settings
        try await until { !model.entries.isLoading }
        #expect(server.executed.last?.text == "stats settings")
        #expect(model.entries.value?.map(\.name) == ["maxbytes", "maxconns"])
        // The numbers at the top are still the ones of the server.
        #expect(model.summary != nil)
        fixture.workspace.perform(.showStatistics)
        #expect(fixture.workspace.tabs.count == 1)
    }

    @Test func aFailureDoesNotLeaveOldNumbers() async throws {
        let server = FakeServer.keys([:])
        server.answer("stats", set([("curr_items", "12")]))
        let (fixture, model) = try await open(server)
        server.fail(.execute, .server(ServerError(message: "ERROR", code: "ERROR")))
        fixture.workspace.perform(.refresh)
        try await until { !model.entries.isLoading }
        #expect(model.entries.value == nil)
        #expect(model.entries.failure != nil)
        fixture.workspace.perform(.refresh)
        try await until { model.entries.value != nil }
    }

    @Test func onlyMemcachedHasThem() async throws {
        let fixture = try await Fixture.keys()
        #expect(!fixture.workspace.canPerform(.showStatistics))
    }

    @Test(arguments: [
        ("nothing", []),
        ("empty server", [("get_hits", "0"), ("get_misses", "0"), ("bytes", "0"), ("limit_maxbytes", "0")]),
        ("nonsense", [("curr_items", "-1"), ("bytes", "1e400"), ("uptime", "99999999999999999999999"), ("get_hits", "nan"), ("evictions", "many")]),
    ] as [(String, [(String, String)])])
    func strangeNumbersDoNotBreakTheSummary(_ name: String, _ rows: [(String, String)]) {
        let summary = ServerSummary(rows.enumerated().map { StatisticsTabModel.Entry(id: $0, name: $1.0, value: $1.1) })
        switch name {
        case "nothing": #expect(summary.figures.isEmpty)
        case "empty server": #expect(summary.figures == [ServerSummary.Figure(name: "Memory", value: "0 B"), ServerSummary.Figure(name: "Hit rate", value: "–", note: "0 reads")])
        default: #expect(summary.figures.map(\.name) == ["Uptime"])
        }
    }
}
