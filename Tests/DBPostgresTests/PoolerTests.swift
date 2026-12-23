@testable import DBPostgres
import DBCore
import DBNet
import Foundation
import Testing

/// What is between the app and the server: poolers (PG-5), proxies and databases that sleep.
@Suite struct PoolerTests {
    // MARK: By their address

    @Test(arguments: [
        ("ep-cool-darkness-a1b2c3d4-pooler.us-east-2.aws.neon.tech", 5432, "without “-pooler”"),
        ("aws-0-us-east-1.pooler.supabase.com", 6543, "port 5432"), ("db.abcdefghijklmnopqrst.supabase.co", 6543, "port 5432"),
        ("abcdefghij-useast1-1.horizon.psdb.cloud", 6432, "“|”"), ("SHOP.postgres.database.azure.com", 6432, "port 5432"),
        ("ep-cool-darkness-a1b2c3d4.us-east-2.aws.neon.tech", 5432, nil), ("aws-0-us-east-1.pooler.supabase.com", 5432, nil),
        ("abcdefghij-useast1-1.horizon.psdb.cloud", 5432, nil), ("my-pooler.example.com", 6432, nil), ("neon.tech.example.com", 5432, nil), ("", 6543, nil), ("...", 6432, nil),
    ] as [(String, Int, String?)])
    func knowsThePoolersOfServices(host: String, port: Int, advice: String?) {
        let pooler = TransactionPooler(HostPort(host: host, port: port), parameters: [:])
        #expect((pooler == nil) == (advice == nil))
        if let advice { #expect(pooler?.refusal.contains(advice) == true) }
        // What the pooler says about itself wins, in both ways.
        #expect(TransactionPooler(HostPort(host: host, port: port), parameters: ["pgbouncer.pool_mode": "session"]) == nil)
        #expect(TransactionPooler(HostPort(host: host, port: port), parameters: ["pgbouncer.pool_mode": "transaction"]) != nil)
    }

    // MARK: Dumps

    private func dump(_ settings: FakePostgres.Settings, as host: String = "db.example.com", port: Int = 5432) async throws -> (error: DBError?, server: FakePostgres) {
        let server = try await FakePostgres(settings, answer: FakeDumpCatalog.answer), tools = try FakeTools(script: FakeTools.connected("echo dump"))
        let session = try await server.connect(as: host, port: port, .agent(readOnly: true), tools: tools.tools)
        let file = try tools.folder.file()
        defer { try? file.close() }
        let attending = Task { try await tools.attend() }
        defer { attending.cancel() }
        let error = await dbError { try await session.dump(DumpRequest(format: .postgresCustom), to: DumpWriter(file), progress: { _ in }) }
        return (error, server)
    }

    /// The settings of a dump would stay in a session that other clients use too, so none of them goes out.
    @Test(arguments: [
        ("ep-cool-darkness-a1b2c3d4-pooler.us-east-2.aws.neon.tech", FakePostgres.Front.none, nil),
        ("db.example.com", .none, "transaction"), ("db.example.com", .transactionPooler, nil),
    ] as [(String, FakePostgres.Front, String?)])
    func refusesADumpThroughATransactionPooler(host: String, front: FakePostgres.Front, mode: String?) async throws {
        var settings = FakePostgres.Settings(front: front)
        settings.parameters["pgbouncer.pool_mode"] = mode
        let (error, server) = try await dump(settings, as: host)
        #expect(error?.isUnsupported == true)
        #expect(error?.localizedDescription.contains("pooler") == true)
        #expect(!server.statements.contains { $0.hasPrefix("SET SESSION") || $0.hasPrefix("DISCARD") })
    }

    @Test(arguments: [(FakePostgres.Front.none, nil), (.proxy, nil), (.transactionPooler, "session")] as [(FakePostgres.Front, String?)])
    func copiesThroughWhateverKeepsTheSession(front: FakePostgres.Front, mode: String?) async throws {
        var settings = FakePostgres.Settings(front: front)
        settings.parameters["pgbouncer.pool_mode"] = mode
        let (error, server) = try await dump(settings)
        #expect(error == nil)
        // The second one only finds out what is in front.
        #expect(server.record.current.startups.count == (front == .proxy ? 2 : 1))
    }

    @Test func copiesThroughRDSProxy() async throws {
        let (error, server) = try await dump(.init(front: .transactionPooler), as: "the-proxy.proxy-demo.us-east-1.rds.amazonaws.com")
        #expect(error == nil)
        #expect(server.record.current.startups.count == 1)
    }

    // MARK: Statements

    @Test(arguments: [("SET search_path = shop", true), ("CREATE TEMP TABLE a (b int)", true), ("PREPARE a AS SELECT 1", true), ("LISTEN a", true), ("SET LOCAL a = 1", false),
                      ("SET TRANSACTION READ ONLY", false), ("SELECT 1", false), ("CREATE TABLE temp (a int)", false), ("BEGIN; SET search_path = shop; COMMIT", false)])
    func warnsAboutWhatMayGetLost(statement: String, isWarned: Bool) async throws {
        let server = try await FakePostgres()
        let pooled = try await server.connect(as: "ep-a1b2c3d4-pooler.us-east-2.aws.neon.tech", port: 5432)
        let notices = try await pooled.execute(statement, options: ExecuteOptions()).flatMap(\.notices)
        #expect(notices.contains { $0.contains("pooler") } == isWarned)
        #expect(try await server.connect().execute(statement, options: ExecuteOptions()).flatMap(\.notices) == [])
    }

    // MARK: RDS Proxy

    /// It ignores cancel requests, so waiting for one is a waste of time.
    @Test func leavesAProxyThatCannotCancel() async throws {
        let server = try await FakePostgres { _ in .working }
        let session = try await server.connect(as: "the-proxy.proxy-demo.us-east-1.rds.amazonaws.com", port: 5432, .agent(readOnly: true))
        let running = Task { try await session.execute("SELECT slow()", options: ExecuteOptions()) }
        try await server.eventually("the statement runs") { $0.statements.contains("P:SELECT slow()") }
        let start = ContinuousClock.now
        await session.cancel()
        // Nobody knows whether a statement of the user stopped.
        #expect(await dbError { try await running.value }?.isOutcomeUnknown == true)
        #expect(.now - start < .seconds(5))
        #expect(server.record.current.cancelRequests.isEmpty)
        #expect(await !session.isAlive)
    }

    // MARK: Aurora

    @Test(arguments: [("shop.cluster-c7tj4example.us-east-1.rds.amazonaws.com", true), ("shop.cluster-ro-c7tj4example.us-east-1.rds.amazonaws.com", true),
                      ("db1.c7tj4example.us-east-1.rds.amazonaws.com", false), ("the-proxy.proxy-demo.us-east-1.rds.amazonaws.com", false), ("shop.cluster-a.example.com", false)])
    func explainsThatAuroraMayBeWakingUp(host: String, isExplained: Bool) async throws {
        let server = try await FakePostgres(.init(login: .custom { _ in try await Task.sleep(for: .seconds(60)) }))
        let error = await dbError { try await server.connect(as: host, port: 5432, timeout: .milliseconds(300)) }
        #expect(error?.isTimeout == true)
        #expect(error?.localizedDescription.contains("wake up") == isExplained)
    }

    // MARK: Who enforces read-only (D14)

    @Test func saysWhoEnforcesTheReadOnlyMode() async throws {
        let server = try await FakePostgres()
        #expect(await (try server.connect(.agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try server.connect(.interactive(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await (try server.connect()).readOnlyGuarantee == .unchecked)

        var settings = FakePostgres.Settings()
        settings.banner = "PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2, Redshift 1.0.38698"
        settings.parameters["server_version"] = "8.0.2"
        #expect(await !(try FakePostgres(settings).connect(.agent(readOnly: true))).readOnlyGuarantee.isByServer)
        #expect(await dbError { try await FakePostgres(.init(enforcesReadOnly: false)).connect(.agent(readOnly: true)) }?.isUnsupported == true)
    }
}
