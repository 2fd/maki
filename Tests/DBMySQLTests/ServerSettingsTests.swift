import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let text = FakeColumn(name: "x")
private let price = ColumnInfo(name: "price", typeName: "decimal(5,2)", kind: .decimal)
private let id = ColumnInfo(name: "id", typeName: "int", kind: .integer, isNullable: false, isPrimaryKey: true)

private func update(to value: DBValue, times: Int = 1) -> ChangeSet {
    ChangeSet(object: ObjectRef(name: "items"), columns: [id, price], changes: (1...times).map { .update(identity: ["id": .int(Int64($0))], values: ["price": value]) })
}

/// Saving while the `sql_mode` of the server lets it store something else than what it was given.
@Suite(.timeLimit(.minutes(1))) struct StrictModeTests {
    private static let warning: [FakeValue] = ["Warning", "1264", "Out of range value for column 'price' at row 1"]

    /// A server that refuses a value that does not fit in strict mode, and clamps it otherwise.
    private static func clamp(_ sql: String, _ peer: FakeConnection, defaultMode: String) -> FakeReply? {
        guard sql.hasPrefix("UPDATE") else { return nil }
        let mode = peer.variables.withLock { $0.sqlMode } ?? defaultMode
        return mode.contains("STRICT_") ? .error(1264, "Out of range value for column 'price' at row 1", state: "22003") : .ok(affected: 1, warnings: 1)
    }

    @Test(arguments: ["", "NO_ENGINE_SUBSTITUTION"]) func refusesValuesThatDoNotFit(mode: String) async throws {
        let server = try await FakeServer(.init(sqlMode: mode)) { sql, peer in Self.clamp(sql, peer, defaultMode: mode) }
        let session = try await connect(server)
        let error = await failure { try await session.apply(update(to: .decimal("123456"))) }
        #expect(error == .server(ServerError(message: "Out of range value for column 'price' at row 1", code: "1264", detail: "Change 1 of 1")))
        #expect(server.userStatements == ["START TRANSACTION", "UPDATE `items` SET `price` = 123456 WHERE `id` = 1", "ROLLBACK"])
        #expect(server.statements.last == "SET SESSION sql_mode = '\(mode)'", "the statements of the user keep the mode of the server")
        #expect(await session.isAlive)
    }

    @Test func putsTheModeBackAfterSaving() async throws {
        let server = try await FakeServer(.init(sqlMode: "PIPES_AS_CONCAT")) { sql, _ in sql.hasPrefix("UPDATE") ? .ok(affected: 1) : nil }
        let session = try await connect(server)
        try await session.apply(update(to: .decimal("1.5")))
        #expect(server.statements.suffix(6) == [
            "SELECT @@sql_mode", "SET SESSION sql_mode = 'PIPES_AS_CONCAT,STRICT_TRANS_TABLES'", "START TRANSACTION", "UPDATE `items` SET `price` = 1.5 WHERE `id` = 1", "COMMIT",
            "SET SESSION sql_mode = 'PIPES_AS_CONCAT'",
        ])
    }

    @Test(arguments: ["STRICT_ALL_TABLES", "ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES"]) func leavesStrictServersAlone(mode: String) async throws {
        let server = try await FakeServer(.init(sqlMode: mode)) { sql, _ in sql.hasPrefix("UPDATE") ? .ok(affected: 1, warnings: 1) : nil }
        let session = try await connect(server)
        try await session.apply(update(to: .decimal("1.239")))
        #expect(!server.statements.contains { $0.hasPrefix("SET SESSION sql_mode") })
        #expect(server.userStatements.last == "COMMIT", "a strict server refuses what matters, so its warnings do not")
    }

    /// What was saved is saved, but the session cannot go on in a mode that the user did not choose.
    @Test func givesUpTheConnectionWhenTheModeStays() async throws {
        let server = try await FakeServer(.init(sqlMode: "")) { sql, _ in
            sql == "SET SESSION sql_mode = ''" ? .error(1105, "Unknown error") : sql.hasPrefix("UPDATE") ? .ok(affected: 1) : nil
        }
        let session = try await connect(server)
        try await session.apply(update(to: .decimal("1.5")))
        #expect(await !session.isAlive)
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1, "it connects again")
    }

    /// Notes and other warnings are harmless; a warning of an altered value undoes the change.
    @Test(arguments: [(warning, true), (["Note", "1265", "Data truncated for column 'price' at row 1"], false), (["Warning", "1287", "'x' is deprecated"], false)])
    func readsTheWarningsOfAServerWithoutModes(warning: [FakeValue], isRefused: Bool) async throws {
        let server = try await FakeServer(.init(sqlMode: "")) { sql, _ in
            if sql.contains("sql_mode") { return .error(1193, "Unknown system variable 'sql_mode'") }
            if sql == "SHOW WARNINGS" { return .rows([text, text, text], [warning]) }
            return sql.hasPrefix("UPDATE") ? .ok(affected: 1, warnings: 1) : nil
        }
        let session = try await connect(server)
        let error = await failure { try await session.apply(update(to: .decimal("123456"))) }
        #expect((error != nil) == isRefused)
        if isRefused { #expect(error == .server(ServerError(message: "Out of range value for column 'price' at row 1", code: "1264", detail: "Change 1 of 1"))) }
        #expect(server.userStatements.last == (isRefused ? "ROLLBACK" : "COMMIT"))
    }
}

/// Servers with `autocommit=0` in their configuration or in `init_connect`.
@Suite(.timeLimit(.minutes(1))) struct AutocommitTests {
    @Test func readsDoNotGetInTheWayOfSaving() async throws {
        let server = try await FakeServer(.init(autocommit: false)) { sql, _ in
            sql.hasPrefix("UPDATE") ? .ok(affected: 1) : sql.hasPrefix("SELECT * FROM") ? .rows([text], [["a"]]) : nil
        }
        let session = try await connect(server)
        let page = try await session.browse(BrowseRequest(object: ObjectRef(name: "items"), limit: 10))
        #expect(page.notices.count == 1)
        #expect(page.notices.first?.contains("Autocommit") == true)
        #expect(server.connections[0].status & 1 == 0, "no transaction stays open, which would show old data for ever")
        try await session.apply(update(to: .decimal("1.5")))
        #expect(server.userStatements.last == "COMMIT")

        // The new connection starts with the settings of the server.
        server.connections[0].close()
        while await session.isAlive { try await Task.sleep(for: .milliseconds(2)) }
        _ = try await session.browse(BrowseRequest(object: ObjectRef(name: "items"), limit: 10))
        try await session.apply(update(to: .decimal("1.5")))
        #expect(server.connections.count == 2)
    }

    @Test func saysNothingWhenItWasOn() async throws {
        let server = try await FakeServer()
        #expect(try await connect(server).execute("SELECT 1", options: ExecuteOptions()).first?.notices == [])
    }

    @Test func aServerThatRefusesItStillConnects() async throws {
        let server = try await FakeServer { sql, _ in sql.contains("autocommit") ? .error(1193, "Unknown system variable 'autocommit'") : nil }
        #expect(try await connect(server).execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }
}

/// Statements larger than `max_allowed_packet`.
@Suite(.timeLimit(.minutes(1))) struct MessageSizeTests {
    private static let limit = 65_536
    private static func insert(_ size: Int) -> String { "INSERT INTO t VALUES ('\(String(repeating: "x", count: size))')" }

    @Test func largeStatementsAreNotSent() async throws {
        let server = try await FakeServer(.init(maxAllowedPacket: Self.limit))
        let session = try await connect(server)
        guard case .unsupported(let message) = await failure({ try await session.execute(Self.insert(70_000), options: ExecuteOptions()) }) else { Issue.record("it was sent"); return }
        #expect(message == "The statement takes 70,026 bytes and the server accepts 65,536 at most (max_allowed_packet).")
        #expect(server.userStatements.isEmpty)
        #expect(await session.isAlive)
        #expect(try await session.execute(Self.insert(60_000), options: ExecuteOptions()).count == 1)
    }

    /// Bytes take twice their size in a statement. Nothing starts when one change cannot be sent.
    @Test func largeValuesAreNotSaved() async throws {
        let server = try await FakeServer(.init(maxAllowedPacket: Self.limit))
        let session = try await connect(server)
        let photo = ColumnInfo(name: "photo", typeName: "mediumblob", kind: .binary)
        let changes = ChangeSet(object: ObjectRef(name: "items"), columns: [id, photo], changes: [
            .update(identity: ["id": .int(1)], values: ["photo": .null]), .update(identity: ["id": .int(2)], values: ["photo": .bytes(Data(count: 40_000))]),
        ])
        guard case .unsupported(let message) = await failure({ try await session.apply(changes) }) else { Issue.record("it was sent"); return }
        #expect(message.hasPrefix("Change 2 of 2 takes 80,0"))
        #expect(server.userStatements.isEmpty)
    }

    /// The server refuses less than what it says, for example behind a proxy. It answers before it gets the whole statement and
    /// hangs up, in the first packet or in a later one.
    @Test(arguments: [(5 << 20, 4 << 20), (20 << 20, 4 << 20), (20 << 20, 17 << 20)]) func refusalOfTheServerIsShown(size: Int, limit: Int) async throws {
        let server = try await FakeServer(.init(refusedLength: limit))
        let session = try await connect(server)
        let outcome = await failure { try await session.send(Self.insert(size), .user(isRead: false)) }
        guard case .server(let error) = outcome else {
            Issue.record("the statement did not run: \(String(describing: outcome))")
            return
        }
        #expect(error.code == "1153")
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1, "the session goes on")
    }

    @Test(arguments: ["0", "nonsense", "-1"]) func strangeLimitsAreIgnored(limit: String) async throws {
        let server = try await FakeServer { sql, _ in sql.hasPrefix("SELECT CONNECTION_ID()") ? .rows([text, text, text], [["1", "x", .text(limit)]]) : nil }
        #expect(try await connect(server).execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }
}
