import DBCore
@testable import DBBigQuery
import DBNet
import Foundation
import Testing

/// BQ-4 and D14: a session is read-only because of its token, and the app checks it.
@Suite("BigQuery: read-only", .timeLimit(.minutes(1))) struct ReadOnlyTests {
    private static let scopeRefusal = FakeBigQuery.error(403, "insufficientPermissions", "Request had insufficient authentication scopes.")

    @Test(arguments: [agent, SessionPurpose.interactive(readOnly: true)])
    func theServerRefusesChanges(_ purpose: SessionPurpose) async throws {
        let desk = try Desk { $0.statements["SELECT 1"] = Statement() }
        let session = try await desk.connect(purpose)
        #expect(await session.readOnlyGuarantee.isByServer)
        let probe = try #require(desk.server.calls.first)
        #expect(probe.description == "POST jobs" && probe.isTrial && probe.scopes == [FakeBigQuery.readOnly])

        desk.server.forgetCalls()
        let result = try #require(try await session.execute("SELECT 1", options: ExecuteOptions(rowLimit: 10)).first)
        #expect(result.rows == [[.int(1)]] && result.commandTag == "SELECT 1")
        // The trial with the token that only reads comes first, and only that token runs the statement.
        #expect(desk.server.calls.map { "\($0) \($0.isTrial) \($0.scopes == [FakeBigQuery.readOnly])" } == ["POST queries true true", "POST jobs true false", "POST queries false true"])
        let run = desk.server.calls[2]
        #expect(run.value("maximumBytesBilled") == "1073741824" && run.value("location") == "US" && run.value("useLegacySql") == "0" && run.value("formatOptions.useInt64Timestamp") == "1")
        #expect(run.value("defaultDataset.datasetId") == "sales" && run.value("labels.application") == "maki" && run.value("jobTimeoutMs") == "21600000")
        #expect(run.headers["X-Goog-User-Project"] == "payer")
    }

    /// What Google and BigQuery say, and what comes of it.
    @Test func whoGuaranteesIt() async throws {
        let odd = FakeBigQuery.error(403, "accessDenied", "Access Denied: Project acme: User does not have bigquery.jobs.create permission in project acme.")
        let cases: [(tells: Bool, probe: HTTPResponse?, isByServer: Bool?)] = [(true, nil, true), (false, nil, false), (true, odd, false), (false, odd, nil),
                                                                               (true, FakeBigQuery.json(["status": ["state": "DONE"]]), nil)]
        for (tells, probe, isByServer) in cases {
            let desk = try Desk { ($0.tellsScopes, $0.probe) = (tells, probe) }
            if let isByServer {
                #expect(try await desk.connect(agent).readOnlyGuarantee.isByServer == isByServer)
            } else {
                let error = await failure { try await desk.connect(agent) }
                guard case .unsupported = error else { Issue.record("got \(String(describing: error))"); continue }
            }
        }
    }

    /// The other words for the same refusal.
    @Test(arguments: [
        FakeBigQuery.error(403, "forbidden", "Insufficient scopes", details: [["reason": "ACCESS_TOKEN_SCOPE_INSUFFICIENT"]]),
        HTTPResponse(status: 403, headers: ["www-authenticate": #"Bearer realm="https://accounts.google.com/", error="insufficient_scope""#], body: Data(#"{"error":{"message":"no"}}"#.utf8)),
    ])
    func recognisesTheRefusal(_ probe: HTTPResponse) async throws {
        #expect(try await Desk { $0.probe = probe }.connect(agent).readOnlyGuarantee.isByServer)
    }

    @Test func aTokenThatWritesIsNotUsed() async throws {
        let desk = try Desk { $0.ignoresScopes = true }
        #expect(await message { try await desk.connect(agent) }.contains("can also write"))
        #expect(desk.server.calls.isEmpty)
    }

    /// The normal login of `gcloud` does not have the scope.
    @Test func aLoginWithoutTheScopeIsExplained() async throws {
        let desk = try Desk { $0.granted = [FakeBigQuery.cloud] }
        #expect(await message { try await desk.connect(agent) }.contains("gcloud auth application-default login --scopes="))
        // Without read-only, the wide scope is enough.
        desk.server.change { $0.statements["SELECT 1"] = Statement() }
        let session = try await desk.connect()
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.rows == [[.int(1)]])
        #expect(await session.readOnlyGuarantee == .unchecked)
    }

    /// The names of a statement cannot be looked up with the token that only reads, so nothing runs without the other one.
    @Test func aLoginThatOnlyReadsCannotRunStatements() async throws {
        let desk = try Desk { state in
            state.granted = [FakeBigQuery.readOnly]
            state.statements["SELECT 1"] = Statement()
            (state.tables["acme.sales.orders"], state.rows["acme.sales.orders"]) = (table(), [#"{"f":[{"v":"1"},{"v":"a"}]}"#])
        }
        let session = try await desk.connect(agent)
        #expect(await message { try await session.execute("SELECT 1", options: ExecuteOptions()) }.contains("cannot check it"))
        #expect(desk.server.jobIDs.isEmpty)
        #expect(try await session.describe(ObjectRef(name: "orders")).columns.count == 2)
    }

    @Test func aNewTokenIsCheckedAgain() async throws {
        let desk = try Desk { $0.statements["SELECT 1"] = Statement() }
        let session = try await desk.connect(agent)
        let old = Set(desk.server.tokens)
        desk.server.change { ($0.revoked, $0.ignoresScopes) = (old, true) }
        #expect(await message { try await session.execute("SELECT 1", options: ExecuteOptions()) }.contains("can also write"))
        #expect(desk.server.jobIDs.isEmpty)
    }

    // MARK: Statements

    @Test(arguments: ["INSERT", "UPDATE", "DELETE", "MERGE", "CREATE_TABLE", "DROP_TABLE", "SCRIPT", "CALL", "ASSERT", "EXPORT_DATA", "GRANT_ON_TABLE", "SOMETHING_NEW", nil])
    func onlyQueriesRun(_ type: String?) async throws {
        let desk = try Desk { $0.statements["X"] = Statement(type: type) }
        let session = try await desk.connect(agent)
        #expect(await failure { try await session.execute("X", options: ExecuteOptions()) } != nil)
        #expect(await failure { try await session.estimate("X") } != nil)
        #expect(desk.server.jobIDs.isEmpty)
    }

    /// If BigQuery told one thing in the trial and does another, nobody gets the rows.
    @Test func theTypeIsCheckedAgainWhenItRuns() async throws {
        let desk = try Desk { state in
            state.statements["SELECT 1"] = Statement()
            state.interruptions = [{ call, _ in
                guard call.path == "queries", !call.isTrial else { return nil }
                return FakeBigQuery.json(["jobComplete": true, "statementType": "UPDATE", "jobReference": ["projectId": "acme", "jobId": "j"]])
            }]
        }
        let session = try await desk.connect(agent)
        #expect(await message { try await session.execute("SELECT 1", options: ExecuteOptions()) }.contains("does not call a query"))
    }

    @Test(arguments: [
        ("#legacySQL\nSELECT 1", "Legacy SQL"), ("-- a\n#LegacySQL\nSELECT 1", "Legacy SQL"), ("SELECT 1; SELECT 2", "one statement"), ("SELECT\u{A0}1", "different ways"),
        ("SELECT AI.GENERATE('x')", "AI.GENERATE()"), ("SELECT `ai`.generate('x')", "sends data to a model"), ("SELECT * FROM ML.PREDICT(MODEL sales.m, TABLE sales.orders)", "ML.PREDICT()"),
        ("SELECT * FROM EXTERNAL_QUERY('c', 'DELETE FROM t')", "another database"), ("SELECT OBJ.GET_ACCESS_URL(r, 'rw')", "files"), ("SELECT SAFE.AI.SCORE('x')", "AI.SCORE()"),
        ("SELECT (('x').(AI.CLASSIFY)(['a']))", "AI.CLASSIFY()"), ("GRAPH sales.g MATCH (n) RETURN n", "graph"),
    ])
    func theTextIsNotSent(_ text: String, _ reason: String) async throws {
        let desk = try Desk { $0.statements[text] = Statement() }
        for purpose in [agent, agentThatWrites] {
            let session = try await desk.connect(purpose)
            desk.server.forgetCalls()
            #expect(await message { try await session.execute(text, options: ExecuteOptions()) }.contains(reason))
            #expect(desk.server.calls.isEmpty)
        }
    }

    @Test func oneStatementCanEndWithASemicolon() async throws {
        let desk = try Desk { $0.statements["SELECT 1; -- the end"] = Statement() }
        #expect(try await desk.connect(agent).execute("SELECT 1; -- the end", options: ExecuteOptions()).count == 1)
    }
}
