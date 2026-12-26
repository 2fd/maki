import DBCore
import Foundation
import Testing
@testable import DBAgent

/// Requests that the user approves, from the client to the database and back.
struct PipelineTests {
    @Test func approvedQueryRunsOnceExactlyAsShown() async throws {
        let harness = Harness()
        let steps = Recorder<AgentProgress>()
        let statement = "SELECT 'Ünï\tcode' FROM t"
        async let reply = harness.query("-- For the report:\u{202E} June\nselect 'Ünï\tcode' -- comment \n FROM t;", reason: "Check  the\norders", onProgress: steps.add)
        let request = try await harness.authority.window.question()

        #expect(harness.sessions.opened.isEmpty)
        #expect(request.operation == .query(statement: statement))
        #expect(request.connection == Harness.connection().withID(of: request.connection))
        #expect(request.database == "shop")
        #expect(request.access == .readOnly)
        #expect(request.assessment.kind == .read)
        #expect(request.peer == StubInspector.peer)
        #expect(request.reason == "Check the orders")
        #expect(request.comments == "For the report: June\ncomment")
        #expect(request.rowLimit == 1_000)
        #expect(abs(request.expiresAt.timeIntervalSince(request.receivedAt) - 20) < 5)

        try await harness.authority.approve()
        let result = try await reply
        #expect(result.results.map(\.rows) == [[[.int(1)]]])
        #expect(result.results[0].columns == [ResultColumn(name: "n", typeName: "int8", kind: .integer)])
        #expect(result.notes.isEmpty)
        #expect(steps.values == [.waitingForApproval, .connecting, .running])

        let opened = try #require(harness.sessions.opened.only)
        #expect(opened.purpose == .agent(readOnly: true))
        #expect(opened.config == request.connection)
        let executed = await opened.session.executed
        #expect(executed.map(\.text) == [statement])
        #expect(executed.map(\.options) == [ExecuteOptions(rowLimit: 1_000, timeout: .seconds(5))])
        #expect(await opened.session.closeCount == 1)

        let record = try #require(harness.audit.records.only)
        #expect(record.outcome == .succeeded(rows: 1))
        #expect(record.id == request.id)
        #expect(record.connectionID == request.connection.id)
        #expect(record.connectionName == "Shop shop")
        #expect(record.operation == .query(statement: statement))
        #expect(record.reason == "Check the orders")
        #expect(record.comments == request.comments)
        #expect(record.peer == StubInspector.peer)
        #expect(record.duration != nil)
        #expect(record.wasAnswered)
    }

    @Test func readAndWriteAccessOpensAWritableSession() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(affectedRows: 3, commandTag: "UPDATE 3")] }
        let result = try await harness.query("UPDATE t SET a = 1 WHERE id = 1")
        #expect(result.results.map(\.affectedRows) == [3])
        #expect(harness.sessions.opened.map(\.purpose) == [.agent(readOnly: false)])
        #expect(harness.authority.window.questions.map(\.assessment.kind) == [.write])
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 3)])
    }

    /// SEC-3: a crash in the middle of a statement cannot leave the log without it.
    @Test func theLogHasTheRequestBeforeItRuns() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen { [audit = harness.audit] in
            #expect(audit.records.map(\.outcome) == [.running] && audit.records.map(\.wasAnswered) == [true])
        }
        _ = try await harness.query()
        #expect(harness.audit.arrived.withLock { $0 } == [.running, .succeeded(rows: 1)])
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 1)])
    }

    /// RO-8
    @Test func eachRequestHasItsOwnApprovalAndSession() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        for _ in 0..<3 { _ = try await harness.query() }
        #expect(harness.authority.window.questions.count == 3)
        #expect(Set(harness.authority.window.questions.map(\.digest)).count == 3)
        #expect(Set(harness.sessions.opened.map { ObjectIdentifier($0.session) }).count == 3)
        for opened in harness.sessions.opened { #expect(await opened.session.closeCount == 1) }
    }

    @Test func findsConnectionsByNameWithoutCase() async throws {
        let harness = Harness([Harness.connection("a"), Harness.connection("b")])
        harness.authority.approveAll()
        _ = try await harness.query(on: "sHOP B")
        #expect(harness.sessions.opened.map(\.config.alias) == ["b"])
    }

    /// An alias wins over the name of another connection.
    @Test func aliasGoesBeforeName() async throws {
        var other = Harness.connection("other")
        other.name = "shop"
        let harness = Harness([other, Harness.connection("shop")])
        harness.authority.approveAll()
        _ = try await harness.query(on: "shop")
        #expect(harness.sessions.opened.map(\.config.alias) == ["shop"])
    }

    @Test func anotherDatabaseIsShownAndUsed() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        _ = try await harness.query(database: "reports")
        #expect(harness.authority.window.questions.map(\.database) == ["reports"])
        #expect(harness.sessions.opened.map(\.config.database) == ["reports"])
    }

    /// MongoDB finds the user in the database of the connection, so the login must still use that one.
    @Test func mongoChangesDatabaseAfterTheLogin() async throws {
        let harness = Harness([Harness.connection(engine: .mongodb, database: "accounts")])
        harness.authority.approveAll()
        _ = try await harness.query("db.orders.find({})", database: "reports")
        #expect(harness.authority.window.questions.map(\.database) == ["reports"])
        let opened = try #require(harness.sessions.opened.only)
        #expect(opened.config.database == "accounts")
        #expect(await opened.session.currentDatabase == "reports")
    }

    // MARK: Limits of the reply (SEC-4)

    @Test func rowsAreLimitedBySettings() async throws {
        let harness = Harness(policy: AgentPolicy(maximumRows: 10))
        harness.authority.approveAll()
        harness.sessions.onExecute { _, options in
            [ResultSet(columns: [ResultColumn(name: "n")], rows: (0..<50).map { [.int($0)] }, isTruncated: options.rowLimit == nil)]
        }
        let result = try await harness.query(rowLimit: 5_000)
        #expect(harness.authority.window.questions.map(\.rowLimit) == [10])
        #expect(await harness.sessions.opened[0].session.executed[0].options.rowLimit == 10)
        #expect(result.results[0].rows.count == 10)
        #expect(result.results[0].isTruncated)
        #expect(result.notes == ["The result has more rows. Only the first 10 are included, because of the row limit."])
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 10)])
    }

    /// The driver stopped before the limit of rows, because of its memory.
    @Test func aResultCutByTheDriverIsNotBlamedOnTheRowLimit() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(columns: [ResultColumn(name: "n")], rows: [[.int(1)], [.int(2)]], isTruncated: true)] }
        #expect(try await harness.query().notes == ["The result has more rows. Only the first 2 are included, because the whole result is too large to read. Select fewer rows or columns."])
        #expect(try await harness.query(rowLimit: 2).notes == ["The result has more rows. Only the first 2 are included, because of the row limit."])
    }

    @Test(arguments: [100_000, 3_500_000, Int.max, -1])
    func bytesAreLimited(maximum: Int) async throws {
        let harness = Harness(policy: AgentPolicy(maximumResponseBytes: maximum))
        harness.authority.approveAll()
        // Half of the characters grow when they are encoded.
        let text = String(repeating: "\u{1}a\"é", count: 2_000)
        harness.sessions.onExecute { _, _ in
            [ResultSet(columns: [ResultColumn(name: "t")], rows: (0..<1_000).map { _ in [.text(text)] }, documents: (0..<1_000).map { _ in "{}" })]
        }
        let result = try await harness.query()
        let kept = result.results[0]
        #expect(kept.isTruncated)
        #expect(kept.rows.count < 1_000)
        #expect(maximum == -1 || !kept.rows.isEmpty)
        #expect(kept.documents?.count == kept.rows.count)
        #expect(result.notes.count == 1 && result.notes[0].contains("size limit"))
    }

    @Test func resultsThatDoNotFitAreAnnounced() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)], policy: AgentPolicy(maximumResponseBytes: 20_000))
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in (0..<500).map { _ in ResultSet(affectedRows: 1, commandTag: "INSERT 1") } }
        let result = try await harness.query("INSERT INTO t VALUES (1); INSERT INTO t VALUES (2)")
        #expect(result.results.count < 500)
        #expect(result.notes == ["\(500 - result.results.count) of 500 results were left out, because the reply reached its size limit."])
    }

    @Test func noticesAreLimited() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(notices: (0..<100_000).map { "notice \($0) " + String(repeating: "x", count: 100) })] }
        let notices = try await harness.query().results[0].notices
        #expect(notices.count == 21)
        #expect(notices.last == "99980 more notices were left out.")
    }

    // MARK: Failures of the server

    @Test func serverErrorsArriveWhole() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let server = ServerError(message: "column \"x\" does not exist", code: "42703", detail: "d", hint: "h", position: 7)
        harness.sessions.onExecute { _, _ in throw DBError.server(server) }
        let error = await failure { try await harness.query() }
        #expect(error == AgentError(.serverError, server.message, server: server))
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "column \"x\" does not exist (42703)")])
        #expect(await harness.sessions.opened[0].session.closeCount == 1)
        // The place is of another text than the one of the requester.
        #expect(await failure { try await harness.query("-- why\nSELECT 1") }?.server?.position == nil)
    }

    /// RO-9
    @Test func aQueryThatCannotBeWrittenAgainDoesNotRun() async throws {
        let harness = Harness([Harness.connection(), Harness.connection("file", engine: .mysql), Harness.connection("writer", access: .readWrite)])
        harness.authority.approveAll()
        let unreadable = try #require(await failure { try await harness.query("SELECT FROM WHERE") })
        #expect(unreadable.code == .syntaxError && unreadable.reasons.count == 2 && unreadable.message.contains("could not read this statement"))
        let changed = try #require(await failure { try await harness.query("SELECT 0x1F", on: "file") })
        #expect(changed.code == .unsupported && changed.message.contains("“0x1F”"))
        try await harness.expectNothingRan(.blocked(reasons: [unreadable.message, unreadable.reasons[0]]), .blocked(reasons: [changed.message]))
        // What can write runs as it was sent, with its comments in view.
        _ = try await harness.query("-- why\nSELECT 1", on: "writer")
        #expect(harness.authority.window.questions.map(\.operation) == [.query(statement: "-- why\nSELECT 1")] && harness.authority.window.questions[0].comments == nil)
    }

    @Test(arguments: [
        (DBError.outcomeUnknown("reset by db.internal.example"), AgentErrorCode.outcomeUnknown),
        (.timeout("stopped"), .timeout),
        (.syntax(message: "unexpected token", position: 3), .syntaxError),
        (.unsupported("COPY does not work here"), .unsupported),
        (.protocolViolation("bad frame from db.internal.example"), .connectionFailed),
        (.connection("db.internal.example went away"), .connectionFailed),
        (.cancelled, .serverError),
    ])
    func failuresHaveStableCodes(_ failure: DBError, code: AgentErrorCode) async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw failure }
        let error = try #require(await DBAgentTests.failure { try await harness.query("DELETE FROM t WHERE id = 1") })
        #expect(error.code == code)
        #expect(!error.localizedDescription.contains("db.internal.example"))
        let log = failure.localizedDescription.replacing("db.internal.example", with: "<server>")
        #expect(harness.audit.records.map(\.outcome) == [code == .outcomeUnknown ? .outcomeUnknown(message: log) : .failed(message: log)])
        #expect(harness.audit.records.map(\.wasAnswered) == [true])
    }

    /// CON-9: an error of another kind makes no promise about what it contains.
    @Test func unexpectedErrorsAreNotRepeated() async throws {
        struct Leak: Error, LocalizedError { var errorDescription: String? { Harness.secret } }
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw Leak() }
        let error = try #require(await failure { try await harness.query() })
        #expect(error.code == .internalError)
        #expect(!"\(error) \(harness.audit.records)".contains(Harness.secret))
    }

    /// CLI-1, D7: neither the requester nor the log on the disk learn hosts or users from a connection that fails.
    @Test(arguments: [
        (DBError.connection("Could not reach db.internal.example:5432."), "Could not reach <server>."),
        (.authentication("password authentication failed for user root"), "password authentication failed for user <user>"),
        (.tls("certificate of db.internal.example"), "certificate of <server>"), (.tunnel("ssh root@db.internal.example"), "ssh <user>@<server>"),
        (.timeout("db.internal.example did not answer"), "<server> did not answer"),
        (.server(ServerError(message: "no pg_hba.conf entry for user root", code: "28000")), "no pg_hba.conf entry for user <user> (28000)"),
    ])
    func connectionErrorsKeepTheHostPrivate(_ failure: DBError, log: String) async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen { throw failure }
        let error = try #require(await DBAgentTests.failure { try await harness.query() })
        #expect(error.code == .connectionFailed)
        #expect(!error.localizedDescription.contains("db.internal.example") && !error.localizedDescription.contains("root"))
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: log)])
        #expect(harness.audit.records.map(\.wasAnswered) == [true])
    }

    /// A statement can have the same names as the connection, and the message is about the statement.
    @Test func serverErrorsAboutTheStatementKeepItsNames() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "SELECT denied to user 'root'@'10.0.0.5' for table \"root\"")) }
        #expect(await failure { try await harness.query() }?.message == "SELECT denied to user 'root'@'10.0.0.5' for table \"root\"")
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "SELECT denied to user '<user>' for table \"root\"")])
    }

    /// RO-3: a server without read-only transactions. The drivers write this message, and it tells the user what to do.
    @Test func aServerThatCannotBeReadOnlyIsExplained() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen { throw DBError.unsupported("This server has no read-only transactions.") }
        #expect(await failure { try await harness.query() } == AgentError(.unsupported, "This server has no read-only transactions."))
        #expect(harness.audit.records.map(\.outcome) == [.failed(message: "This server has no read-only transactions.")])
    }

    @Test func endlessErrorMessagesAreCut() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let long = String(repeating: "é", count: 5_000_000)
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: long, detail: long, hint: long)) }
        let error = try #require(await failure { try await harness.query() })
        #expect(error.code == .serverError)
        #expect(error.message.count == 4_001)
    }

    @Test func aFailedBatchSaysThatNothingWasSaved() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "duplicate key")) }
        let error = try #require(await failure { try await harness.query("INSERT INTO t VALUES (1); INSERT INTO t VALUES (1)") })
        #expect(error.reasons == ["It ran in a transaction, so nothing was saved."])
    }

    // MARK: Schema

    @Test func schemaListsObjectsAfterAnApproval() async throws {
        let harness = Harness()
        harness.sessions.onList {
            [
                ObjectInfo(ref: ObjectRef(schema: "public", name: "orders"), estimatedRows: 12, comment: "All orders"),
                ObjectInfo(ref: ObjectRef(schema: "public", name: "totals", kind: .view)),
            ]
        }
        async let reply = harness.send(.run(AgentJob(connection: "shop", operation: .schema(object: nil))))
        #expect(try await harness.authority.window.question().operation == .schema(object: nil))
        #expect(harness.sessions.opened.isEmpty)
        try await harness.authority.approve()
        guard case .result(let result) = try await reply else { throw NeverHappened(description: "The reply is not a result") }
        #expect(result.results.map(\.commandTag) == ["objects"])
        #expect(result.results[0].columns.map(\.name) == ["schema", "name", "kind", "estimated_rows", "comment"])
        #expect(result.results[0].rows == [
            [.text("public"), .text("orders"), .text("table"), .int(12), .text("All orders")],
            [.text("public"), .text("totals"), .text("view"), .null, .null],
        ])
        let session = harness.sessions.opened[0].session
        #expect(await session.executed.isEmpty)
        #expect(await session.closeCount == 1)
        #expect(harness.sessions.opened.map(\.purpose) == [.agent(readOnly: true)])
        #expect(harness.audit.records.map(\.outcome) == [.succeeded(rows: 2)])
    }

    @Test(arguments: [
        (Engine.postgres, "orders", ObjectRef(name: "orders")), (.postgres, "sales.Orders", ObjectRef(schema: "sales", name: "Orders")),
        (.postgres, "\"a.b\".\"say \"\"hi\"\"\"", ObjectRef(schema: "a.b", name: "say \"hi\"")), (.mysql, "`a.b`", ObjectRef(name: "a.b")),
        (.mongodb, "system.users", ObjectRef(name: "system.users", kind: .collection)),
    ])
    func schemaDescribesOneObject(engine: Engine, text: String, object: ObjectRef) async throws {
        let harness = Harness([Harness.connection(engine: engine)])
        harness.authority.approveAll()
        harness.sessions.set(structure: ObjectStructure(
            ref: object, columns: [ColumnInfo(name: "id", typeName: "int8", kind: .integer, isNullable: false, isPrimaryKey: true)],
            indexes: [IndexInfo(name: "i", columns: ["a", "b"], isUnique: true, method: "btree")],
            foreignKeys: [ForeignKeyInfo(name: "f", columns: ["c"], target: ObjectRef(schema: "s", name: "t"), targetColumns: ["id"])]))
        guard case .result(let result) = try await harness.send(.run(AgentJob(connection: "shop", operation: .schema(object: text)))) else {
            throw NeverHappened(description: "The reply is not a result")
        }
        #expect(await harness.sessions.opened[0].session.described == [object])
        #expect(result.results.map(\.commandTag) == ["columns", "indexes", "foreign keys"])
        #expect(result.results.map(\.rows) == [
            [[.text("id"), .text("int8"), .bool(false), .null, .bool(true), .null]],
            [[.text("i"), .text("a, b"), .bool(true), .text("btree"), .null]],
            [[.text("f"), .text("c"), .text("s.t"), .text("id"), .null, .null]],
        ])
    }

    /// An empty list would say that the server has no tables.
    @Test(arguments: [nil, "users"]) func schemaWithoutADatabaseAsksForOne(object: String?) async throws {
        let harness = Harness([Harness.connection(engine: .mysql, database: nil)])
        harness.authority.approveAll()
        let request = AgentRequest.run(AgentJob(connection: "shop", operation: .schema(object: object)))
        #expect(await failure { try await harness.send(request) } == AgentError(.unsupported, "This connection has no default database. Choose one with --database."))
        harness.sessions.set(databases: ["shop", "staging\u{1B}[2J"])
        #expect(await failure { try await harness.send(request) }?.message == "This connection has no default database. Choose one with --database: shop, staging [2J.")
        // With its database, the name is enough.
        harness.sessions.set(structure: ObjectStructure(ref: ObjectRef(schema: "shop", name: "users"), columns: []))
        _ = try await harness.send(.run(AgentJob(connection: "shop", operation: .schema(object: "shop.users"))))
        #expect(await harness.sessions.opened.last?.session.described == [ObjectRef(schema: "shop", name: "users")])
    }

    @Test(arguments: ["a.b.c", "\"open", ".name", "schema."])
    func schemaRefusesNamesItCannotRead(text: String) async throws {
        let harness = Harness()
        let error = await failure { try await harness.send(.run(AgentJob(connection: "shop", operation: .schema(object: text)))) }
        #expect(error?.code == .malformedRequest)
        #expect(harness.authority.window.questions.isEmpty)
        try await harness.expectNothingRan(.blocked(reasons: ["Write the object as name or schema.name. Quote names that have dots."]))
    }

    // MARK: Without a statement

    /// CLI-1
    @Test func connectionsShowOnlyWhatAgentsMayKnow() async throws {
        let harness = Harness([Harness.connection("b", access: .readWrite), Harness.connection("hidden", access: .off), Harness.connection("a", engine: .redis)])
        #expect(try await harness.send(.connections) == .connections([
            AgentConnection(alias: "a", name: "Shop a", engine: .redis, environment: .staging, access: .readOnly),
            AgentConnection(alias: "b", name: "Shop b", engine: .postgres, environment: .staging, access: .readWrite),
        ]))
        #expect(harness.authority.window.questions.isEmpty)
    }

    @Test func statusCountsWhatWaits() async throws {
        let harness = Harness()
        let query = harness.start()
        _ = try await harness.authority.window.question()
        #expect(try await harness.send(.status) == .status(AgentStatus(version: AppIdentity.version, isLocked: false, isPaused: false, pendingRequests: 1)))
        harness.authority.window.answer(0, .denied(.deniedByUser))
        _ = await query.result
        #expect(try await harness.send(.status) == .status(AgentStatus(version: AppIdentity.version, isLocked: false, isPaused: false, pendingRequests: 0)))
    }
}

extension ConnectionConfig {
    func withID(of other: ConnectionConfig) -> ConnectionConfig {
        var copy = self
        copy.id = other.id
        return copy
    }
}

extension Array {
    /// The element of an array that must have exactly one.
    var only: Element? { count == 1 ? self[0] : nil }
}
