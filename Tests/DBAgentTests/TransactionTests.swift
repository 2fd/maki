import DBCore
import DBPolicy
import Foundation
import Testing
@testable import DBAgent

/// `--no-transaction`, and the transaction that everything else has (TX-1, TX-2, TX-3).
struct TransactionTests {
    private func ask(_ harness: Harness, _ statement: String, _ alias: String = "shop", usesTransaction: Bool = true) async throws -> AgentReply {
        try await harness.send(.run(AgentJob(connection: alias, operation: .query(statement: statement), timeout: .seconds(5), usesTransaction: usesTransaction)))
    }

    private static let d1 = ConnectionConfig(name: "Edge", engine: .sqlite, password: "token", alias: "edge", agentAccess: .readWrite, service: .d1(D1Database(accountID: "a", databaseID: "b")))

    /// Also a read, because it is about the access and not about the statement.
    @Test(arguments: ["DELETE FROM t", "SELECT 1", "VACUUM", "nonsense ("]) func aReadOnlyConnectionRefusesTheOption(_ statement: String) async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let error = try #require(await failure { try await ask(harness, statement, usesTransaction: false) })
        #expect(error.code == .blockedByPolicy && error.code.exitCode == 4 && error.message.contains("needs permission to update"))
        #expect(harness.authority.window.questions.isEmpty && harness.sessions.opened.isEmpty)
        #expect(harness.audit.records.map(\.outcome) == [.blocked(reasons: [error.message])])
    }

    @Test func aWriteIsInATransactionUnlessTheAgentSaysNo() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        _ = try await ask(harness, "UPDATE t SET a = 1 WHERE b = 2; DELETE FROM u WHERE a = 1")
        _ = try await ask(harness, "VACUUM t", usesTransaction: false)
        #expect(harness.authority.window.questions.map(\.transaction) == [.inside, .declined])
        var options: [Bool] = []
        for opened in harness.sessions.opened { options += await opened.session.executed.map(\.options.isAtomic) }
        #expect(options == [true, false])
        #expect(harness.audit.records.map(\.transaction) == [.inside, .declined])
    }

    /// The window would say something that is not true.
    @Test(arguments: ["DELETE FROM t; COMMIT", "VACUUM t"]) func whatCannotBeInsideIsRefusedWithoutAsking(_ statement: String) async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        let error = try #require(await failure { try await ask(harness, statement) })
        #expect(error.code == .unsupported && error.reasons.last?.contains("--no-transaction") == true)
        #expect(harness.authority.window.questions.isEmpty && harness.sessions.opened.isEmpty)
    }

    @Test func eachServiceSaysWhatItHas() async throws {
        let harness = Harness([Harness.connection("keys", engine: .redis, access: .readWrite, database: nil), Harness.connection("reader"), Self.d1])
        harness.authority.approveAll()
        for (alias, statement) in [("keys", "SET a 1"), ("keys", "GET a"), ("reader", "SELECT 1"), ("edge", "DELETE FROM t WHERE a = 1")] { _ = try await ask(harness, statement, alias) }
        #expect(harness.authority.window.questions.map(\.transaction) == [.unavailable, nil, .inside, .inside])
        // The transaction of a session that only reads is its own.
        #expect(await harness.sessions.opened[2].session.executed.map(\.options.isAtomic) == [false])
    }

    @Test func theApprovalIsForTheTransactionToo() {
        func digest(_ use: TransactionUse?) -> Data {
            ApprovalRequest(id: UUID(uuid: UUID_NULL), receivedAt: .distantPast, expiresAt: .distantFuture, peer: StubInspector.peer, connection: Self.d1, database: nil, operation: .query(statement: "x"), access: .readWrite,
                            assessment: StatementAssessment(kind: .write, statementCount: 1), reason: nil, rowLimit: 1, transaction: use).digest
        }
        #expect(Set([digest(nil), digest(.inside), digest(.declined), digest(.unavailable)]).count == 4)
    }

    @Test func aFailureInsideSaysThatNothingWasSaved() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "no", code: "23505")) }
        #expect(await failure { try await ask(harness, "DELETE FROM t; DELETE FROM u") }?.reasons == ["It ran in a transaction, so nothing was saved."])
        #expect(await failure { try await ask(harness, "DELETE FROM t; DELETE FROM u", usesTransaction: false) }?.reasons == ["The statements before the one that failed may have run."])
        harness.sessions.onExecute { _, _ in throw DBError.outcomeUnknown("lost") }
        #expect(await failure { try await ask(harness, "DELETE FROM t") }?.code == .outcomeUnknown)
    }

    @Test func theOptionIsOnlyForAQuery() async throws {
        let invocation = try ArgumentParser.parse(["query", "shop", "VACUUM", "--no-transaction"])
        #expect(invocation.action == .query(JobOptions(connection: "shop", usesTransaction: false), .text("VACUUM")))
        #expect(throws: UsageError.self) { try ArgumentParser.parse(["schema", "shop", "--no-transaction"]) }
        #expect(throws: UsageError.self) { try ArgumentParser.parse(["query", "shop", "VACUUM", "--no-transaction=yes"]) }
        for usesTransaction in [true, false] {
            let job = AgentJob(connection: "shop", operation: .query(statement: "x"), usesTransaction: usesTransaction)
            guard case .request(let decoded) = try WireCoding.decode(ClientMessage.self, from: try WireCoding.encode(ClientMessage.request(.run(job)))) else { Issue.record("not a request"); continue }
            #expect(decoded == .run(job))
        }
    }
}
