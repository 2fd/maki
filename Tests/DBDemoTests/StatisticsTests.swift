import DBCore
import DBDemo
import Foundation
import Testing

/// What the statistics screen of Memcached reads (KV-3).
@Suite("Demo statistics", .timeLimit(.minutes(1)))
struct StatisticsTests {
    private func statistics(_ command: String, _ session: any KeyValueSession) async throws -> [String: String] {
        let result = try #require(try await session.execute(command, options: ExecuteOptions(rowLimit: 10_000)).first)
        #expect(result.columns.map(\.name) == ["name", "value"] && result.notices.isEmpty)
        let pairs = result.rows.map { ($0[0].displayText ?? "", $0[1].displayText ?? "") }
        #expect(!pairs.isEmpty && pairs.allSatisfy { !$0.0.isEmpty && !$0.1.isEmpty })
        // A name that appears twice would not be believable.
        return try #require(Set(pairs.map(\.0)).count == pairs.count ? Dictionary(uniqueKeysWithValues: pairs) : nil)
    }

    private func sum(_ values: [String: String], _ suffix: String) -> Int { values.filter { $0.key.hasSuffix(suffix) }.values.compactMap(Int.init).reduce(0, +) }

    @Test func theNumbersAgree() async throws {
        let session = try await openKeys(.memcached), keys = try await session.scanKeys(pattern: nil, cursor: nil, limit: 10_000).keys
        let general = try await statistics("stats", session)
        func number(_ name: String) throws -> Int { try #require(general[name].flatMap(Int.init), "\(name) is missing") }
        #expect(try number("curr_items") == keys.count)
        #expect(try number("cmd_get") == number("get_hits") + number("get_misses"))
        #expect(try number("bytes") > keys.compactMap(\.sizeBytes).reduce(0, +) && number("bytes") < number("limit_maxbytes"))
        #expect(try number("curr_connections") <= number("max_connections") && number("total_items") >= number("curr_items"))
        #expect(await session.serverInfo.version == general["version"])

        let items = try await statistics("stats items", session), slabs = try await statistics("stats slabs", session)
        #expect(sum(items, ":number") == keys.count && sum(slabs, ":used_chunks") == keys.count)
        #expect(try sum(items, ":mem_requested") == number("bytes"))
        #expect(try await statistics("stats settings", session)["maxbytes"] == general["limit_maxbytes"])
    }

    @Test func followsTheKeys() async throws {
        let session = try await openKeys(.memcached), before = try await statistics("stats", session)
        try await session.mutate(.delete(keys: [Data("product:1".utf8)]))
        #expect(try await statistics("stats", session)["curr_items"].flatMap(Int.init) == before["curr_items"].flatMap(Int.init).map { $0 - 1 })
    }

    @Test func worksWithoutKeysAndInReadOnlySessions() async throws {
        let session = try await openKeys(.memcached)
        try await session.mutate(.delete(keys: session.scanKeys(pattern: nil, cursor: nil, limit: 10_000).keys.map(\.rawKey)))
        #expect(try await session.execute("stats items", options: ExecuteOptions()).first?.rows.isEmpty == true)
        #expect(try await statistics("stats", try await openKeys(.memcached, readOnly: true))["bytes"] != "0")
    }

    @Test func onlyMemcachedHasThem() async throws {
        #expect(try await openKeys(.redis).execute("STATS", options: ExecuteOptions()).first?.notices.isEmpty == false)
    }
}
