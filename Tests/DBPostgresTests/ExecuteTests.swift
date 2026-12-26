import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct ExecuteTests {
    private static let number = [FakeColumn("n", OID.int4)]

    @Test func returnsOneResultPerStatement() async throws {
        let server = try await FakePostgres { text in
            text.hasPrefix("SELECT") ? .rows(Self.number, [["1"], ["2"]]) : text.hasPrefix("CREATE") ? .command("CREATE TABLE") : .command("INSERT 0 3")
        }
        let results = try await server.connect().execute("CREATE TABLE t (n int); INSERT INTO t VALUES (1), (2), (3);\nSELECT n FROM t;", options: .init())
        #expect(results.map(\.commandTag) == ["CREATE TABLE", "INSERT 0 3", "SELECT 2"])
        #expect(results.map(\.affectedRows) == [nil, 3, nil])
        #expect(results.map(\.columns.count) == [0, 0, 1])
        #expect(results[2].rows == [[.int(1)], [.int(2)]])
        #expect(!results[2].isTruncated)
    }

    @Test(arguments: [("UPDATE 7", 7), ("DELETE 0", 0), ("MERGE 2", 2), ("INSERT 0 1", 1), ("SELECT 5", 5), ("BEGIN", nil), ("CREATE INDEX", nil),
                      ("INSERT 0 99999999999999999999", nil), ("UPDATE -1", nil), ("", nil)] as [(String, Int?)])
    func readsAffectedRows(tag: String, expected: Int?) async throws {
        let server = try await FakePostgres { _ in .command(tag) }
        #expect(try await server.connect().execute("DO it", options: .init()).first?.affectedRows == expected)
    }

    /// Each statement is its own transaction, as in psql, so the first one stays.
    @Test func stopsAtTheFirstErrorAndPointsAtIt() async throws {
        let server = try await FakePostgres { text in
            text.contains("boom") ? .error(code: "42P01", message: "relation \"boom\" does not exist", extra: ["P": "20", "H": "Check the name.", "D": "More."])
                : .command("INSERT 0 1")
        }
        let session = try await server.connect()
        let marker = server.statements.count
        let text = "INSERT INTO t VALUES ('👩‍🚀'); SELECT '👍', * FROM boom; INSERT INTO t VALUES (2)"
        let error = await dbError { try await session.execute(text, options: .init()) }?.serverError
        #expect(error?.message == "relation \"boom\" does not exist")
        #expect(error?.hint == "Check the name.")
        #expect(error?.detail == "More.")
        // Character 20 of the second statement. The emoji before it takes one character for the server and two UTF-16 units here.
        let expected = (text as NSString).range(of: "boom").location
        #expect(error?.position == expected)
        #expect(server.statements(after: marker).count == 2)
        #expect(try await session.execute("INSERT INTO t VALUES (3)", options: .init()).count == 1)
    }

    @Test(arguments: ["0", "-4", "999", "x", "99999999999999999999"]) func ignoresPositionsOutsideTheText(position: String) async throws {
        let server = try await FakePostgres { _ in .error(code: "42601", message: "syntax error", extra: ["P": position]) }
        let error = await dbError { try await server.connect().execute("SELEC 1", options: .init()) }?.serverError
        #expect(error?.message == "syntax error")
        #expect(error?.position == nil)
    }

    @Test(arguments: ["", "   \n", "-- nothing\n", ";;"]) func returnsNothingForAnEmptyText(text: String) async throws {
        let server = try await FakePostgres()
        #expect(try await server.connect().execute(text, options: .init()).isEmpty)
        #expect(try await server.connect(.agent(readOnly: true)).execute(text, options: .init()).isEmpty)
    }

    /// The server closes a string at another place than the lexer when backslashes escape, so cutting the text would be a guess.
    @Test func sendsTheTextWholeWhenItCannotBeCutSafely() async throws {
        var settings = FakePostgres.Settings()
        settings.parameters["standard_conforming_strings"] = "off"
        let server = try await FakePostgres(settings) { _ in .command("SELECT 1") }
        let session = try await server.connect()
        let text = "SELECT 'a\\'; SELECT 2"
        _ = try await session.execute(text, options: .init())
        #expect(server.record.current.received.first?.range(of: Bytes.message("Q", Bytes().string(text))) != nil)
    }

    /// The lexer marks this common idiom as ambiguous because of other servers. PostgreSQL reads it in only one way.
    @Test func cutsTheTextAtBackslashStringsToo() async throws {
        let server = try await FakePostgres { $0.hasPrefix("SELECT") ? .endlessRows(Self.number, ["1"]) : .command("DELETE 1") }
        let results = try await server.connect().execute("DELETE FROM t WHERE a = 1; SELECT n FROM t WHERE a LIKE 'x%' ESCAPE '\\'", options: .init(rowLimit: 2))
        #expect(results.map(\.isTruncated) == [false, true])
    }

    @Test func keepsNoticesButNotWithoutLimit() async throws {
        let server = try await FakePostgres { .notices($0.contains("many") ? 5000 : 2, then: "DO") }
        let session = try await server.connect()
        #expect(try await session.execute("DO few", options: .init()).first?.notices == ["NOTICE: step 0", "NOTICE: step 1"])
        let notices = try await session.execute("DO many", options: .init()).first?.notices
        #expect(notices?.count == 201)
        #expect(notices?.last == "… and 4800 more notices.")
    }

    @Test func rejectsAZeroByteBeforeSendingAnything() async throws {
        let server = try await FakePostgres()
        let session = try await server.connect()
        let marker = server.statements.count
        #expect(await dbError { try await session.execute("DELETE FROM t WHERE a = 'x\0y'", options: .init()) } != nil)
        #expect(server.statements(after: marker).isEmpty)
        #expect(await session.isAlive)
    }

    // MARK: COPY

    @Test(arguments: ["COPY t FROM STDIN", "copy t (a, b) from stdin with (format csv)", "COPY (SELECT 1 FROM stdin) TO STDOUT", "/* x */ COPY t TO stdout"])
    func refusesClientCopiesBeforeSendingAnything(text: String) async throws {
        let server = try await FakePostgres()
        for purpose in [SessionPurpose.interactive(readOnly: false), .agent(readOnly: true)] {
            let session = try await server.connect(purpose)
            let marker = server.statements.count
            #expect(await dbError { try await session.execute("\(purpose.isReadOnly ? "" : "DELETE FROM t; ")\(text)", options: .init()) }?.isUnsupported == true)
            #expect(server.statements(after: marker).isEmpty)
        }
    }

    @Test func allowsCopiesInsideTheServer() async throws {
        let server = try await FakePostgres { _ in .command("COPY 12") }
        #expect(try await server.connect().execute("COPY stdin FROM '/srv/data.csv'", options: .init()).first?.affectedRows == 12)
    }

    /// The text does not look like a COPY, so the server starts one.
    @Test(arguments: [Reply.copyIn, .copyOut(rows: 5, tag: "COPY 5"), .copyOut(rows: 200_000, tag: "COPY 200000")])
    func leavesCopyModeAndStaysInStep(reply: Reply) async throws {
        let server = try await FakePostgres { $0 == "sneaky" ? reply : .rows(Self.number, [["7"]]) }
        for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
            let session = try await server.connect(purpose)
            #expect(await dbError { try await session.execute("sneaky", options: .init()) }?.isUnsupported == true)
            #expect(try await session.execute("SELECT 7", options: .init()).first?.rows == [[.int(7)]])
        }
    }

    // MARK: Row limit

    @Test(arguments: [(3, 3, false), (3, 2, true), (3, 4, false), (3, 0, true), (0, 0, false)])
    func marksOnlyResultsThatWereCut(available: Int, limit: Int, isTruncated: Bool) async throws {
        let server = try await FakePostgres { _ in .rows(Self.number, (0..<available).map { ["\($0)"] }) }
        for purpose in [SessionPurpose.interactive(readOnly: false), .agent(readOnly: true)] {
            let result = try await server.connect(purpose).execute("SELECT n FROM t", options: .init(rowLimit: limit)).first
            #expect(result?.rows == (0..<min(available, limit)).map { [.int(Int64($0))] })
            #expect(result?.isTruncated == isTruncated)
        }
    }

    @Test func stopsAnEndlessReadAndStaysUsable() async throws {
        let server = try await FakePostgres { $0.contains("endless") ? .endlessRows(Self.number, ["9"]) : .rows(Self.number, [["1"]]) }
        for purpose in [SessionPurpose.interactive(readOnly: false), .agent(readOnly: true)] {
            let session = try await server.connect(purpose)
            let result = try await session.execute("SELECT n FROM endless", options: .init(rowLimit: 250)).first
            #expect(result?.rows.count == 250)
            #expect(result?.isTruncated == true)
            #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
        }
        // One for each read, and another one after each second without an answer, if this Mac is that busy.
        #expect(server.record.current.cancelRequests.count >= 2)
    }

    /// There is no way to cancel, so the server counts the rows.
    @Test func stopsAnEndlessReadOnlyReadWithoutAKey() async throws {
        let server = try await FakePostgres(.init(secret: nil)) { _ in .endlessRows(Self.number, ["9"]) }
        let session = try await server.connect(.agent(readOnly: true))
        let result = try await session.execute("SELECT n FROM endless", options: .init(rowLimit: 250, timeout: .seconds(10))).first
        #expect(result?.rows.count == 250)
        #expect(result?.isTruncated == true)
        #expect(await session.isAlive)
    }

    /// RDS Proxy gives a key and does nothing with the request. The first time costs a moment, and then the server counts the rows.
    @Test func learnsThatAServerIgnoresTheCancellation() async throws {
        var settings = FakePostgres.Settings()
        settings.ignoresCancelRequests = true
        let server = try await FakePostgres(settings) { _ in .endlessRows(Self.number, ["9"]) }
        let id = UUID(), clock = ContinuousClock()
        var requests = 0
        for attempt in 0..<3 {
            // Every request of an agent has a session of its own.
            let session = try await server.connect(attempt == 1 ? .agent(readOnly: true) : .interactive(readOnly: true)) { $0.id = id }
            var results: [ResultSet] = []
            let time = try await clock.measure { results = try await session.execute("SELECT n FROM endless", options: .init(rowLimit: 250)) }
            #expect(results.first?.rows.count == 250 && results.first?.isTruncated == true)
            #expect(time < .seconds(6))
            // It does not ask again.
            if attempt == 0 { requests = server.record.current.cancelRequests.count }
            #expect(requests > 0 && server.record.current.cancelRequests.count == requests)
            #expect(await session.isAlive == (attempt > 0))
        }
    }

    /// Whether it arrives before the cancellation is a matter of luck.
    @Test func hidesAFailureInARowOverTheLimit() async throws {
        let server = try await FakePostgres { _ in .rowsThenError(Self.number, [["1"], ["2"], ["3"]], code: "22012", message: "division by zero") }
        for purpose in [SessionPurpose.interactive(readOnly: false), .agent(readOnly: true)] {
            let results = try await server.connect(purpose).execute("SELECT n FROM t", options: .init(rowLimit: 2))
            #expect(results.map(\.rows) == [[[.int(1)], [.int(2)]]])
            #expect(results.map(\.isTruncated) == [true])
        }
    }

    /// Statements after the one that was cut still run.
    @Test func continuesAfterACutStatement() async throws {
        let server = try await FakePostgres { $0.contains("endless") ? .endlessRows(Self.number, ["9"]) : .command("INSERT 0 1") }
        let results = try await server.connect().execute("SELECT n FROM endless; INSERT INTO t VALUES (1)", options: .init(rowLimit: 1))
        #expect(results.map(\.isTruncated) == [true, false])
        #expect(results.last?.affectedRows == 1)
    }

    /// Cancelling these could undo a write, so the rest of the rows is read and dropped.
    @Test(arguments: ["INSERT INTO t SELECT 1 RETURNING n", "WITH w AS (DELETE FROM t RETURNING n) SELECT n FROM w", "SELECT audit(n) FROM t",
                      "SELECT other.count(n) FROM t", "SELECT \"Count\"(n) FROM t", "EXPLAIN ANALYZE UPDATE t SET n = 1", "FETCH ALL FROM c", "CALL p()"])
    func neverCancelsWhatMayWrite(text: String) async throws {
        let server = try await FakePostgres { _ in .rows(Self.number, (0..<60_000).map { ["\($0)"] }, tag: "INSERT 0 60000") }
        let result = try await server.connect().execute(text, options: .init(rowLimit: 10)).first
        #expect(result?.rows.count == 10)
        #expect(result?.isTruncated == true)
        #expect(result?.commandTag == "INSERT 0 60000")
        #expect(server.record.current.cancelRequests.isEmpty)
    }

    /// The error of a cancellation would abort the transaction, with what the user did before in it.
    @Test func neverCancelsInsideATransaction() async throws {
        let server = try await FakePostgres { $0.hasPrefix("SELECT") ? .rows(Self.number, (0..<60_000).map { ["\($0)"] }) : .command("UPDATE 1") }
        let session = try await server.connect()
        let results = try await session.execute("BEGIN; UPDATE t SET n = 1; SELECT n FROM t; COMMIT", options: .init(rowLimit: 10))
        #expect(results.map(\.commandTag) == ["BEGIN", "UPDATE 1", "SELECT 60000", "COMMIT"])
        #expect(results[2].isTruncated)
        #expect(server.record.current.cancelRequests.isEmpty)
    }

    @Test func reportsAnErrorHalfwayThroughTheRows() async throws {
        let server = try await FakePostgres { _ in .rowsThenError(Self.number, [["1"], ["2"]], code: "22012", message: "division by zero") }
        let session = try await server.connect()
        #expect(await dbError { try await session.execute("SELECT 1/n FROM t", options: .init()) }?.serverError?.code == "22012")
        #expect(await session.isAlive)
    }
}
