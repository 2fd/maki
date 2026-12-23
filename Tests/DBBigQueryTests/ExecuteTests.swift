import DBCore
@testable import DBBigQuery
import DBNet
import Foundation
import Synchronization
import Testing

@Suite("BigQuery: statements", .timeLimit(.minutes(1))) struct ExecuteTests {
    private static func numbers(_ count: Int) -> [String] { (0..<count).map { #"{"f":[{"v":"\#($0)"}]}"# } }
    private static func ints(_ range: Range<Int>) -> [ResultRow] { range.map { [.int(Int64($0))] } }

    // MARK: Rows

    @Test(arguments: [agent, person])
    func pages(_ purpose: SessionPurpose) async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(rows: Self.numbers(25), pageSize: 10, questions: 3) }
        let session = try await desk.connect(purpose)
        func run(_ limit: Int?) async throws -> ResultSet { try #require(try await session.execute("SELECT n", options: ExecuteOptions(rowLimit: limit)).first) }

        var result = try await run(nil)
        #expect(result.rows == Self.ints(0..<25) && !result.isTruncated && result.commandTag == "SELECT 25" && result.duration > .zero)
        #expect(result.columns == [ResultColumn(name: "n", typeName: "INT64", kind: .integer)])
        #expect(desk.server.calls.filter { $0.query["pageToken"] != nil }.count == 2)
        result = try await run(12)
        #expect(result.rows == Self.ints(0..<12) && result.isTruncated)
        result = try await run(25)
        #expect(result.rows.count == 25 && !result.isTruncated)
        result = try await run(0)
        #expect(result.rows.isEmpty && result.isTruncated && result.columns.count == 1)
    }

    @Test func aHugeResultIsCut() async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(rows: Self.numbers(1000), pageSize: 100) }
        var pace = Desk.quick
        pace.resultSize = 32 * 150
        let result = try #require(try await desk.connect(pace: pace).execute("SELECT n", options: ExecuteOptions()).first)
        #expect(result.rows.count == 150 && result.isTruncated && result.notices.contains { $0.contains("stopped reading") })
    }

    /// A server that never sends the last page, and one that sends too much.
    @Test func oddPages() async throws {
        let desk = try Desk { state in
            state.statements["SELECT n"] = Statement()
            state.interruptions = [{ call, _ in
                guard call.path.hasPrefix("queries/") else { return nil }
                return FakeBigQuery.json(["jobComplete": true, "schema": ["fields": [["name": "n", "type": "INTEGER"]]], "pageToken": "again"])
            }]
        }
        #expect(await message { try await desk.connect().execute("SELECT n", options: ExecuteOptions()) }.contains("never the last one"))
        desk.server.change { $0.interruptions = [{ call, _ in
            guard call.path.hasPrefix("queries/") else { return nil }
            return HTTPResponse(status: 200, body: Data((#"{"jobComplete":true,"rows":"# + String(repeating: "[", count: 100_000)).utf8))
        }] }
        #expect(await failure { try await desk.connect().execute("SELECT n", options: ExecuteOptions()) } != nil)
    }

    @Test func saysWhatItRead() async throws {
        let desk = try Desk { $0.statements = ["a": Statement(), "b": Statement(isCached: true)] }
        let session = try await desk.connect(agent)
        let read = try #require(try await session.execute("a", options: ExecuteOptions()).first), cached = try #require(try await session.execute("b", options: ExecuteOptions()).first)
        #expect(read.notices == ["BigQuery read 50 MiB and charges for 50 MiB."] && read.bytesRead == 50 << 20 && read.bytesBilled == 50 << 20)
        #expect(cached.notices == ["BigQuery answered from its cache, which is free."] && cached.bytesRead == 0 && cached.bytesBilled == 0)
    }

    /// Only the first answer of a query says what BigQuery charges. Slow ones, and all of the ones that can write, have it in their job.
    @Test func saysWhatItCharges() async throws {
        let desk = try Desk { state in
            state.statements = ["fast": Statement(), "slow": Statement(questions: 2), "cached": Statement(isCached: true), "slow cached": Statement(isCached: true, questions: 2),
                                "UPDATE t": Statement(type: "UPDATE", affected: 3, questions: 2), "BEGIN": Statement(type: "SCRIPT", children: [Statement(), Statement(type: "UPDATE", affected: 1)])]
        }
        for (purpose, text) in [(agent, "fast"), (agent, "slow"), (person, "fast"), (person, "slow"), (agentThatWrites, "UPDATE t"), (person, "BEGIN")] {
            for result in try await desk.connect(purpose).execute(text, options: ExecuteOptions()) {
                #expect(result.bytesRead == 50 << 20 && result.bytesBilled == 50 << 20 && result.notices == ["BigQuery read 50 MiB and charges for 50 MiB."], "\(purpose) \(text)")
            }
        }
        for (purpose, text) in [(agent, "cached"), (agent, "slow cached"), (person, "cached")] {
            let result = try #require(try await desk.connect(purpose).execute(text, options: ExecuteOptions()).first)
            #expect(result.bytesBilled == 0 && result.notices == ["BigQuery answered from its cache, which is free."])
        }
        desk.server.forgetCalls()
        _ = try await desk.connect(agent).execute("fast", options: ExecuteOptions())
        #expect(!desk.server.calls.contains { $0.path.hasPrefix("jobs/") })
    }

    /// The query is done, whatever happens to the question about its price.
    @Test(arguments: [(agentThatWrites, "UPDATE t"), (person, "SELECT n")])
    func aChargeThatNobodyTells(_ purpose: SessionPurpose, _ text: String) async throws {
        let desk = try Desk { state in
            state.statements = ["UPDATE t": Statement(type: "UPDATE", affected: 3), "SELECT n": Statement()]
            state.interruptions = [{ call, _ in
                if call.path.hasPrefix("jobs/") { throw DBError.connection("lost") }
                return nil
            }]
        }
        let result = try #require(try await desk.connect(purpose).execute(text, options: ExecuteOptions()).first)
        #expect((result.affectedRows == 3 || result.rows == Self.ints(1..<2)) && result.bytesRead == 50 << 20 && result.bytesBilled == nil && result.notices == ["BigQuery read 50 MiB. It did not say how much it charges."])
    }

    // MARK: Limits

    @Test func theLimitOfBytesAlwaysGoes() async throws {
        let desk = try Desk { $0.statements = ["a": Statement(bytes: 5000), "w": Statement(type: "UPDATE", bytes: 5000, affected: 1)] }
        for purpose in [agent, agentThatWrites, person] {
            let session = try await desk.connect(purpose, limit: 1000)
            let text = purpose.isReadOnly ? "a" : "w"
            guard case .server(let error) = await failure({ try await session.execute(text, options: ExecuteOptions()) }) else { Issue.record("it ran"); continue }
            #expect(error.code == "bytesBilledLimitExceeded" && error.hint?.contains(ByteText.size(1000)) == true)
        }
        #expect(desk.server.jobIDs.isEmpty)
        // Zero is not “no limit”.
        _ = await failure { try await desk.connect(limit: 0).execute("a", options: ExecuteOptions()) }
        #expect(desk.server.calls.last?.value("configuration.query.maximumBytesBilled") == "1")
    }

    private static func place(_ server: FakeBigQuery) -> String? { server.calls.last { !$0.isTrial && $0.method == "POST" }.flatMap { $0.value("location") ?? $0.value("jobReference.location") } }

    @Test(arguments: [agent, person])
    func theRegionAlwaysGoes(_ purpose: SessionPurpose) async throws {
        let desk = try Desk { state in
            state.statements = ["far": Statement(location: "europe-west1"), "any": Statement(), "schema": Statement(location: "EU", isFoundEverywhere: false)]
            state.datasets = ["acme.sales": "EU", "acme.far": "europe-west1"]
        }
        let open = BigQueryProject(project: "acme"), written = BigQueryProject(project: "acme", dataset: "sales", location: "us-east1")
        // Of the data that the statement names, when the connection says none. The one of the default dataset is only a guess.
        for (place, text, region) in [(open, "far", "europe-west1"), (open, "any", "US"), (Desk.place, "far", "europe-west1"), (Desk.place, "any", "EU"), (Desk.place, "schema", "EU"), (written, "any", "us-east1")] {
            let session = try await desk.connect(purpose, place)
            #expect(try await session.estimate(text).region == region)
            _ = try await session.execute(text, options: ExecuteOptions())
            #expect(Self.place(desk.server) == region)
        }
        // What the user wrote is no guess.
        desk.server.forgetCalls()
        #expect(await message { try await desk.connect(purpose, written).execute("far", options: ExecuteOptions()) }.contains("only finds data of its region, and this one is for us-east1"))
        #expect(desk.server.calls.filter { $0.isTrial && $0.body.contains("far") }.count == 1)
    }

    /// The first answer is the one about what the user sent.
    @Test(arguments: [agent, person])
    func whatIsNowhereIsNotFound(_ purpose: SessionPurpose) async throws {
        let count = Counter()
        let desk = try Desk { state in
            state.statements["gone"] = Statement()
            state.interruptions = [{ call, _ in
                guard call.isTrial, call.body.contains("gone") else { return nil }
                return FakeBigQuery.error(404, "notFound", "Not found: Table \(count.next())")
            }]
        }
        let told = await message { try await desk.connect(purpose).execute("gone", options: ExecuteOptions()) }
        #expect(told.contains("Table 1") && told.contains("this one is for US") && count.next() == 3 && desk.server.jobIDs.isEmpty)
        // Without a region in the answer, nobody knows where to run it.
        desk.server.change { $0.interruptions = [{ call, _ in
            guard call.isTrial, call.body.contains("gone") else { return nil }
            return call.body.contains(#""location""#) ? FakeBigQuery.error(404, "notFound", "Not found: Table 1") : FakeBigQuery.json(["statementType": "SELECT", "jobComplete": true])
        }] }
        #expect(await message { try await desk.connect(purpose).execute("gone", options: ExecuteOptions()) }.contains("Table 1"))
        #expect(desk.server.jobIDs.isEmpty)
    }

    // MARK: Changes

    @Test(arguments: [agentThatWrites, person])
    func changesHaveAJobOfTheApp(_ purpose: SessionPurpose) async throws {
        let desk = try Desk { $0.statements["UPDATE t"] = Statement(type: "UPDATE", affected: 3, questions: 2) }
        let result = try #require(try await desk.connect(purpose).execute("UPDATE t", options: ExecuteOptions()).first)
        #expect(result.affectedRows == 3 && result.commandTag == "UPDATE 3" && result.columns.isEmpty)
        let ids = desk.server.jobIDs
        #expect(ids.count == 1 && ids[0].hasPrefix("maki_"))
        #expect(desk.server.calls("POST jobs").map(\.isTrial) == [true, false] && desk.server.calls("POST queries").isEmpty)
    }

    @Test(arguments: ["CREATE_TABLE", "DROP_TABLE", "SCRIPT", "CALL", "EXPORT_DATA", "LOAD_DATA", "GRANT_ON_TABLE", "SOMETHING_NEW"])
    func agentsOnlyChangeRows(_ type: String) async throws {
        let desk = try Desk { $0.statements["X"] = Statement(type: type, tables: []) }
        #expect(await message { try await desk.connect(agentThatWrites).execute("X", options: ExecuteOptions()) }.contains("agents can run queries and changes of rows"))
        #expect(desk.server.jobIDs.isEmpty)
        _ = try await desk.connect().execute("X", options: ExecuteOptions())
        #expect(desk.server.jobIDs.count == 1)
    }

    @Test func aTableThatWasMadeIsNoResult() async throws {
        let desk = try Desk { state in
            state.statements["CREATE TABLE t AS SELECT 1 AS n"] = Statement(type: "CREATE_TABLE_AS_SELECT")
            state.interruptions = [{ call, _ in
                guard call.path.hasPrefix("queries/") else { return nil }
                return FakeBigQuery.json(["jobComplete": true, "totalRows": "0", "schema": ["fields": [["name": "n", "type": "INTEGER"]]]])
            }]
        }
        let result = try #require(try await desk.connect().execute("CREATE TABLE t AS SELECT 1 AS n", options: ExecuteOptions()).first)
        #expect(result.columns.isEmpty && result.commandTag == "CREATE TABLE AS SELECT" && result.affectedRows == nil)
    }

    @Test func scriptsGiveOneResultForEachStatement() async throws {
        let text = "DECLARE x INT64; SELECT 1; UPDATE t SET a = 1 WHERE TRUE; SELECT 2"
        let desk = try Desk { state in
            state.statements[text] = Statement(type: "SCRIPT", children: [
                Statement(type: nil), Statement(), Statement(type: "UPDATE", affected: 7), Statement(rows: Self.numbers(25), pageSize: 10),
            ])
        }
        let results = try await desk.connect().execute(text, options: ExecuteOptions(rowLimit: 20))
        #expect(results.map(\.commandTag) == ["SELECT 1", "UPDATE 7", "SELECT 20"] && results.map(\.isTruncated) == [false, false, true])
        #expect(results[1].affectedRows == 7 && results[2].rows == Self.ints(0..<20))

        // The script ran: what fails later is told, and is no error.
        desk.server.change { $0.interruptions = [{ call, _ in call.query["parentJobId"] == nil ? nil : FakeBigQuery.error(403, "accessDenied", "no") }] }
        let told = try await desk.connect().execute(text, options: ExecuteOptions())
        #expect(told.count == 1 && told[0].notices.first?.contains("The script ran, but") == true)
    }

    // MARK: Lost answers

    /// The job was made, and the answer got lost: the app finds the job instead of asking for it again (ENG-4).
    @Test func aLostAnswerIsLookedFor() async throws {
        let desk = try Desk { state in
            state.statements["UPDATE t"] = Statement(type: "UPDATE", affected: 3)
            state.interruptions = [{ call, _ in
                if call.description == "POST jobs", !call.isTrial { throw DBError.outcomeUnknown("lost") }
                return nil
            }]
        }
        let result = try #require(try await desk.connect().execute("UPDATE t", options: ExecuteOptions()).first)
        #expect(result.affectedRows == 3 && desk.server.jobIDs.count == 1)
    }

    @Test func aStatementThatNobodyFindsIsUnknown() async throws {
        let desk = try Desk { state in
            state.statements = ["UPDATE t": Statement(type: "UPDATE", affected: 3), "a": Statement()]
            state.interruptions = [{ call, _ in
                if call.description == "POST jobs", !call.isTrial { throw DBError.outcomeUnknown("lost") }
                return call.path.hasPrefix("jobs/") ? FakeBigQuery.error(404, "notFound", "Not found: Job") : nil
            }]
        }
        let session = try await desk.connect()
        guard case .outcomeUnknown(let message) = await failure({ try await session.execute("UPDATE t", options: ExecuteOptions()) }) else { Issue.record("it is not unknown"); return }
        #expect(message.contains("maki_"))
        #expect(desk.server.calls("POST jobs").filter { !$0.isTrial }.count == 1)
        // A query changes nothing, so nobody has to worry.
        guard case .connection = await failure({ try await session.execute("a", options: ExecuteOptions()) }) else { Issue.record("a query is not unknown"); return }
    }

    /// The request never left.
    @Test func aConnectionThatFailsIsNotUnknown() async throws {
        let desk = try Desk { state in
            state.statements["UPDATE t"] = Statement(type: "UPDATE", affected: 3)
            state.interruptions = [{ call, _ in
                if call.description == "POST jobs", !call.isTrial { throw DBError.connection("no route") }
                return nil
            }]
        }
        #expect(await failure { try await desk.connect().execute("UPDATE t", options: ExecuteOptions()) } == .connection("no route"))
    }

    /// The network fails while the job runs.
    @Test func aJobIsFollowedThroughABadNetwork() async throws {
        let count = Counter()
        let desk = try Desk { state in
            state.statements["UPDATE t"] = Statement(type: "UPDATE", affected: 3, questions: 4)
            state.interruptions = [{ call, _ in
                guard call.path.hasPrefix("queries/") else { return nil }
                switch count.next() {
                case 1: throw DBError.connection("lost")
                case 2: return FakeBigQuery.error(503, "backendError", "try again")
                case 4: return HTTPResponse(status: 502, body: Data("<html>".utf8))
                default: return nil
                }
            }]
        }
        #expect(try await desk.connect().execute("UPDATE t", options: ExecuteOptions()).first?.affectedRows == 3)
    }

    @Test func theJobTellsHowAChangeEnded() async throws {
        let desk = try Desk { state in
            state.statements = ["UPDATE t": Statement(type: "UPDATE", affected: 3),
                                "UPDATE b": Statement(type: "UPDATE", failure: .init(reason: "invalidQuery", message: "UPDATE must match at most one source row"))]
            state.interruptions = [{ call, _ in call.path.hasPrefix("queries/") ? FakeBigQuery.error(403, "accessDenied", "no results") : nil }]
        }
        let session = try await desk.connect()
        let result = try #require(try await session.execute("UPDATE t", options: ExecuteOptions()).first)
        #expect(result.affectedRows == 3 && result.notices.contains { $0.contains("its result could not be read") })
        #expect(await failure { try await session.execute("UPDATE b", options: ExecuteOptions()) }?.reason == "invalidQuery")
        desk.server.change { $0.interruptions.append { call, _ in call.path.hasPrefix("jobs/") ? FakeBigQuery.error(403, "accessDenied", "no job") : nil } }
        guard case .outcomeUnknown = await failure({ try await session.execute("UPDATE t", options: ExecuteOptions()) }) else { Issue.record("nobody can know"); return }
    }

    @Test func anExpiredTokenIsReplaced() async throws {
        let desk = try Desk { $0.statements["UPDATE t"] = Statement(type: "UPDATE", affected: 3) }
        let session = try await desk.connect(), old = Set(desk.server.tokens)
        desk.server.change { $0.revoked = old }
        #expect(try await session.execute("UPDATE t", options: ExecuteOptions()).first?.affectedRows == 3)
        #expect(desk.server.jobIDs.count == 1)
        desk.server.change { $0.expiresIn = 0 }
        let short = Set(desk.server.tokens)
        desk.server.change { $0.revoked = short; $0.granted = [] }
        #expect(await failure { try await session.execute("UPDATE t", options: ExecuteOptions()) } != nil)
    }

    // MARK: Stopping

    @Test(arguments: [agent, person], [true, false])
    func cancellingStopsTheJob(_ purpose: SessionPurpose, _ isByTask: Bool) async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(questions: -1) }
        let session = try await desk.connect(purpose)
        let work = Task { try await session.execute("SELECT n", options: ExecuteOptions()) }
        try await eventually { !desk.server.jobIDs.isEmpty }
        if isByTask { work.cancel() } else { await session.cancel() }
        #expect(await failure { try await work.value } == .cancelled)
        #expect(desk.server.cancelled == desk.server.jobIDs)
        #expect(desk.server.calls.last { $0.path.hasSuffix("/cancel") }?.query["location"] == "US")
        #expect(await session.isAlive)
        desk.server.change { $0.statements["a"] = Statement() }
        #expect(try await session.execute("a", options: ExecuteOptions()).count == 1)
    }

    /// The sidebar keeps loading while the user stops a query, and closing stops both.
    @Test func cancellingLeavesTheLists() async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(questions: -1) }
        let session = try await desk.connect(), isBlocked = Mutex(true)
        desk.server.change { $0.interruptions = [{ call, _ in call.path == "datasets" && isBlocked.withLock { $0 } ? FakeBigQuery.error(503, "backendError", "busy") : nil }] }
        let query = Task { try await session.execute("SELECT n", options: ExecuteOptions()) }
        try await eventually { !desk.server.jobIDs.isEmpty }
        #expect(await failure { try await session.listSchemas() }?.reason == "backendError")
        isBlocked.withLock { $0 = false }
        async let schemas = session.listSchemas()
        await session.cancel()
        #expect(try await schemas == ["sales"])
        #expect(await failure { try await query.value } == .cancelled)
    }

    /// Before BigQuery says which job it is.
    @Test func cancellingRightAway() async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(questions: -1) }
        let session = try await desk.connect(agent)
        desk.server.change { $0.interruptions = [{ call, _ in
            if call.path == "queries", !call.isTrial { Task { await session.cancel() } }
            return nil
        }] }
        #expect(await failure { try await session.execute("SELECT n", options: ExecuteOptions()) } == .cancelled)
        #expect(desk.server.cancelled == desk.server.jobIDs)
        // During the trial there is no job to stop.
        desk.server.change { $0.interruptions = [{ call, _ in
            if call.isTrial { Task { await session.cancel() } }
            return nil
        }] }
        for _ in 0..<20 { #expect(await failure { try await session.execute("SELECT n", options: ExecuteOptions()) } == .cancelled) }
        #expect(desk.server.cancelled == desk.server.jobIDs)
    }

    @Test(arguments: [agent, person])
    func aLimitOfTime(_ purpose: SessionPurpose) async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(questions: -1) }
        let session = try await desk.connect(purpose)
        #expect(await failure { try await session.execute("SELECT n", options: ExecuteOptions(timeout: .milliseconds(100))) } == .timeout("The query took longer than 100 milliseconds and was stopped."))
        #expect(desk.server.cancelled == desk.server.jobIDs && desk.server.jobIDs.count == 1)
        let run = try #require(desk.server.calls.first { $0.method == "POST" && !$0.isTrial })
        #expect((run.value("jobTimeoutMs") ?? run.value("configuration.jobTimeoutMs")) == "100")
        // BigQuery can be faster.
        desk.server.change { $0.statements["SELECT n"] = Statement(failure: .init(status: 499, reason: "stopped", message: "Operation timed out after 9 seconds.")) }
        guard case .timeout = await failure({ try await session.execute("SELECT n", options: ExecuteOptions(timeout: .seconds(9))) }) else { Issue.record("not a timeout"); return }
    }

    /// BigQuery does not say that it stopped.
    @Test func aStopWithoutAnswer() async throws {
        let desk = try Desk { state in
            state.statements = ["SELECT n": Statement(questions: -1), "UPDATE t": Statement(type: "UPDATE", affected: 1, questions: -1)]
            state.ignoresCancellation = true
        }
        let session = try await desk.connect(), options = ExecuteOptions(timeout: .milliseconds(20))
        guard case .timeout = await failure({ try await session.execute("SELECT n", options: options) }) else { Issue.record("a query is over for the user"); return }
        guard case .outcomeUnknown(let message) = await failure({ try await session.execute("UPDATE t", options: options) }) else { Issue.record("a change is not"); return }
        #expect(message.contains("maki_"))
    }

    @Test func aChangeThatWasStopped() async throws {
        let desk = try Desk { $0.statements = ["UPDATE t": Statement(type: "UPDATE", affected: 1, questions: -1), "BEGIN": Statement(type: "SCRIPT", questions: -1), "fast": Statement(type: "UPDATE", affected: 9, questions: 40)] }
        let session = try await desk.connect(), options = ExecuteOptions(timeout: .milliseconds(20))
        guard case .timeout = await failure({ try await session.execute("UPDATE t", options: options) }) else { Issue.record("it changed nothing"); return }
        #expect(await message { try await session.execute("BEGIN", options: options) }.contains("ended before keep their changes"))
        // It was faster than the request to stop it, so it did its work, and saying something else would be wrong.
        desk.server.change { $0.ignoresCancellation = true }
        #expect(try await session.execute("fast", options: options).first?.affectedRows == 9)
    }

    @Test func closingStopsEverything() async throws {
        let desk = try Desk { $0.statements["SELECT n"] = Statement(questions: -1) }
        let session = try await desk.connect(agent)
        let work = [0, 1].map { _ in Task { try await session.execute("SELECT n", options: ExecuteOptions()) } }
        try await eventually { desk.server.jobIDs.count == 2 }
        await session.close()
        #expect(desk.server.cancelled.count == 2)
        for task in work { #expect(await failure { try await task.value } == .cancelled) }
        #expect(await !session.isAlive)
        #expect(await failure { try await session.ping() } == .connection("The session is closed."))
        await session.close()
    }
}
