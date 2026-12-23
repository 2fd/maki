import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private func replaced(_ names: String) -> String { "Somebody replaced, altered or dropped \(names) during the copy, so some of their rows may be missing in it. Make the copy again." }

/// A server where somebody swaps two tables during the copy, as online migrations do.
///
/// The manual does not say whether a transaction sees the change in the lists of the server, so these tests have both cases.
private final class Migration: Sendable {
    enum Moment: Sendable { case beforeTheSnapshot, afterTheSnapshot, afterTheRows }
    private struct State {
        var isDone = false
        var isInTransaction = false
    }

    private let state = Mutex(State())
    private let moment: Moment
    private let hasStableLists: Bool
    private let before: FakeShop
    private let after: FakeShop

    init(_ moment: Moment, hasStableLists: Bool = true, from before: FakeShop, to after: FakeShop) {
        (self.moment, self.hasStableLists, self.before, self.after) = (moment, hasStableLists, before, after)
    }

    var shop: FakeShop { FakeShop(override: { sql, peer in try await self.respond(to: sql, peer) }) }

    private func respond(to sql: String, _ peer: FakeConnection) async throws -> FakeReply? {
        let shop = state.withLock { state in
            let isStart = sql.hasPrefix("START TRANSACTION WITH"), isTrigger = switch moment {
            case .beforeTheSnapshot: isStart
            case .afterTheSnapshot: sql.hasPrefix("SAVEPOINT")
            case .afterTheRows: sql.hasPrefix("ROLLBACK TO")
            }
            if isTrigger { state.isDone = true }
            if isStart { state.isInTransaction = true }
            if sql == "ROLLBACK" { state.isInTransaction = false }
            let isOld = !state.isDone || (hasStableLists && state.isInTransaction && moment != .beforeTheSnapshot && sql.contains("information_schema"))
            return isOld ? before : after
        }
        return try await shop.respond(to: sql, peer)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ReplacedTableTests {
    private static let old = FakeShop(tables: [
        .init(name: "_t_new", rows: [["1"]], created: "2026-02-02 02:02:02"), .init(name: "t", rows: [["1"], ["2"], ["3"]]), .init(name: "u", rows: [["1"]]),
    ])
    /// The new one was there before the copy, so the server gives the rows that it had at that moment, without an error.
    private static let new = FakeShop(tables: [.init(name: "_t_old"), .init(name: "t", rows: [["1"]], created: "2026-02-02 02:02:02"), .init(name: "u", rows: [["1"]])])
    private static let request = DumpRequest(format: .sql, objects: [ObjectRef(name: "t"), ObjectRef(name: "u")])

    @Test(arguments: [Migration.Moment.beforeTheSnapshot, .afterTheSnapshot, .afterTheRows], [true, false])
    fileprivate func aTableTakesThePlaceOfAnotherOne(moment: Migration.Moment, hasStableLists: Bool) async throws {
        let copy = try await dump(Migration(moment, hasStableLists: hasStableLists, from: Self.old, to: Self.new).shop, Self.request)
        #expect(copy.report.warnings == [onlyTheChosen, replaced("“t”")])
        #expect(try copy.file.text.hasSuffix("-- Dump completed\n"))
        let rows = try await dump(Migration(moment, hasStableLists: hasStableLists, from: Self.old, to: Self.new).shop,
                                  DumpRequest(format: .sql, objects: Self.request.objects, content: .dataOnly))
        #expect(rows.report.warnings == [replaced("“t”")])
    }

    @Test func aTableThatAppearsOrGoesAway() async throws {
        let without = FakeShop(tables: [.init(name: "u")]), with = FakeShop(tables: [.init(name: "t"), .init(name: "u")])
        #expect(try await dump(Migration(.beforeTheSnapshot, from: without, to: with).shop).report.warnings == [replaced("“t”")])
        #expect(try await dump(Migration(.afterTheRows, from: with, to: without).shop, DumpRequest(format: .sql, objects: [ObjectRef(name: "t")])).report.warnings
            == [onlyTheChosen, replaced("“t”")])
    }

    /// The times have to be the ones of now: MySQL 8 keeps its answers for a day, and a transaction can see the old ones.
    @Test func asksOutsideOfTheTransaction() async throws {
        let server = try await Self.old.start()
        #expect(try await dump(try await connect(server, .agent(readOnly: true))).report.warnings.isEmpty)
        let statements = server.statements
        let times = statements.indices.filter { statements[$0] == FakeShop.creationTimes }
        #expect(times.count == 2)
        let start = try #require(statements.firstIndex { $0.hasPrefix("START TRANSACTION WITH") }), end = try #require(statements[start...].firstIndex(of: "ROLLBACK"))
        let setting = try #require(statements.firstIndex(of: "SET SESSION information_schema_stats_expiry = 0"))
        #expect(setting < times[0] && times[0] < start && end < times[1])
        #expect(statements[start..<end].contains { $0.hasSuffix("FROM `u`") })
    }

    @Test func aServerThatDoesNotSayTheTimes() async throws {
        var other = Self.old
        other.tables[1].created = nil
        #expect(try await dump(other).report.warnings == [
            "The server does not say when it created “t”, so this app cannot tell whether somebody replaced them during the copy. In that case, some of their rows may be missing in it.",
        ])
        var refused = Self.old
        refused.override = { sql, _ in sql == FakeShop.creationTimes ? .ok() : nil }
        #expect(try await dump(refused).report.warnings.count == 1)
    }

    @Test func onlyForTheRowsOfASnapshot() async throws {
        let request = DumpRequest(format: .sql, content: .structureOnly), server = try await Self.old.start()
        #expect(try await dump(try await connect(server), request).report.warnings.isEmpty)
        #expect(!server.statements.contains(FakeShop.creationTimes), "a definition is always the one of now")
        // Without a snapshot the report already says that the tables can be of different moments.
        var other = Self.old
        other.tables[1].created = nil
        other.override = { sql, _ in sql.hasPrefix("START TRANSACTION") ? .error(1064, "syntax error") : nil }
        #expect(try await dump(other).report.warnings.count == 1)
        // The rows of this one are not in the copy.
        #expect(try await dump(FakeShop(tables: [.init(name: "remote", engine: "FEDERATED", created: nil)])).report.warnings.count == 1)
    }
}
