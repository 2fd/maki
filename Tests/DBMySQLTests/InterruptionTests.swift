import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private let number = FakeColumn(name: "n", type: 8, length: 20, characterSet: 63)
private let interrupted = FakeReply.error(1317, "Query execution was interrupted", state: "70100")

/// Rows without an end, until a `KILL QUERY` arrives, as `SELECT` over a table that is too large to download.
private let endlessRows = FakeReply.custom { peer in
    try await peer.send(peer.head([number]))
    var next = 0
    while !peer.takeKill() {
        try await peer.send((next..<next + 100).map { FakeWire.row([.text("\($0)")]) })
        next += 100
    }
    try await peer.answer(interrupted)
}

/// No answer until a `KILL QUERY` arrives.
private func waiting(then reply: FakeReply = interrupted) -> FakeReply {
    .custom { peer in
        try await peer.waitForKill()
        try await peer.answer(reply)
    }
}

/// Waits until the server got a statement.
private func arrival(of sql: String, at server: FakeServer) async throws {
    while !server.statements.contains(sql) { try await Task.sleep(for: .milliseconds(2)) }
}

@Suite(.timeLimit(.minutes(1))) struct RowLimitTests {
    @Test func stopsAnEndlessResultAndGoesOn() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT n FROM huge" ? endlessRows : nil }
        let session = try await connect(server)
        let result = try #require(try await session.execute("SELECT n FROM huge", options: ExecuteOptions(rowLimit: 250)).first)
        #expect(result.isTruncated)
        #expect(result.rows.count == 250)
        #expect(result.rows.last == [.int(249)])
        #expect(server.userStatements.contains("KILL QUERY 1"))
        // Nothing of the old result is left, and the late order to stop does not reach the next statement.
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).first?.commandTag == "OK")
        #expect(server.connections.count == 2, "the session keeps its connection")
    }

    @Test(arguments: [(3, 3, false), (3, 4, true), (0, 1, true), (5, 3, false)]) func limitIsExact(limit: Int, available: Int, isTruncated: Bool) async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT n" ? .rows([number], (0..<available).map { [.text("\($0)")] }) : nil }
        let result = try #require(try await connect(server).execute("SELECT n", options: ExecuteOptions(rowLimit: limit)).first)
        #expect(result.rows.count == min(limit, available))
        #expect(result.isTruncated == isTruncated)
        #expect(server.connections.count == 1, "the few rows left are read, without a second connection")
    }

    /// Stopping a statement that may write would undo part of it: its rows are read and thrown away instead.
    @Test(arguments: ["CALL report()", "SELECT audit_log(n) FROM t", "SELECT n FROM t FOR UPDATE", "SELECT n FROM t LOCK IN SHARE MODE", "INSERT INTO t VALUES (1) RETURNING n"])
    func neverStopsAWrite(sql: String) async throws {
        let server = try await FakeServer { received, _ in
            guard received == sql else { return nil }
            return .custom { peer in
                try await peer.send(peer.head([number]) + (0..<20).map { FakeWire.row([.text("\($0)")]) })
                try await Task.sleep(for: .milliseconds(150)) // enough for a second connection to arrive
                try await peer.send(peer.end(status: 2))
            }
        }
        let session = try await connect(server, tuning: .fast)
        let result = try #require(try await session.execute(sql, options: ExecuteOptions(rowLimit: 10)).first)
        #expect(result.rows.count == 10)
        #expect(result.isTruncated)
        #expect(server.userStatements == [sql])
    }

    /// A failure after the limit matters for a write, and not for a read.
    @Test func failureAfterTheLimit() async throws {
        let failing = FakeReply.custom { peer in
            try await peer.send(peer.head([number]) + (0..<20).map { FakeWire.row([.text("\($0)")]) } + [FakeWire.error(1205, "Lock wait timeout exceeded")])
        }
        let server = try await FakeServer { sql, _ in sql.contains("rows") ? failing : nil }
        let session = try await connect(server)
        #expect(try await session.execute("SELECT rows", options: ExecuteOptions(rowLimit: 5)).first?.rows.count == 5)
        #expect(await failure { try await session.execute("CALL rows()", options: ExecuteOptions(rowLimit: 5)) } == .server(ServerError(message: "Lock wait timeout exceeded", code: "1205")))
    }

    @Test func sizeLimits() async throws {
        var tuning = MySQLSession.Tuning.fast
        tuning.limits.row = 20_000
        tuning.limits.bytes = 50_000
        let server = try await FakeServer { sql, _ in
            switch sql {
            case "SELECT wide": .rows([FakeColumn(name: "t")], [["a"], [.text(String(repeating: "x", count: 30_000))], ["b"]])
            case "SELECT many": .rows([FakeColumn(name: "t")], Array(repeating: [.text(String(repeating: "x", count: 10_000))], count: 20))
            default: nil
            }
        }
        let session = try await connect(server, tuning: tuning)
        guard case .unsupported = await failure({ try await session.execute("SELECT wide", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        let many = try #require(try await session.execute("SELECT many", options: ExecuteOptions()).first)
        #expect(many.isTruncated)
        #expect(many.rows.count == 4)
        #expect(many.notices.count == 1)
        try await session.ping()
    }

    /// 2 GB go by; what is kept is what was asked for.
    @Test func memoryStaysBounded() async throws {
        let batch = Array(repeating: FakeWire.row([.text(String(repeating: "x", count: 100_000))]), count: 20)
        let server = try await FakeServer { sql, _ in
            guard sql == "CALL big()" else { return nil }
            return .custom { peer in
                try await peer.send(peer.head([FakeColumn(name: "t")]))
                for _ in 0..<1000 { try await peer.send(batch) }
                try await peer.send(peer.end(status: 2))
            }
        }
        let session = try await connect(server)
        let before = residentBytes()
        let result = try #require(try await session.execute("CALL big()", options: ExecuteOptions(rowLimit: 10)).first)
        #expect(result.rows.count == 10)
        #expect(residentBytes() - before < 1 << 30)
    }

    private func residentBytes() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.resident_size) : 0
    }
}

@Suite(.timeLimit(.minutes(1))) struct CancellationTests {
    @Test func cancelStopsTheServerAndKeepsTheSession() async throws {
        let server = try await FakeServer { sql, _ in sql == "UPDATE t SET a = 1" ? waiting() : nil }
        let session = try await connect(server)
        async let outcome = failure { try await session.execute("UPDATE t SET a = 1; DELETE FROM t", options: ExecuteOptions()) }
        try await arrival(of: "UPDATE t SET a = 1", at: server)
        await session.cancel()
        #expect(await outcome == .cancelled)
        #expect(server.userStatements == ["UPDATE t SET a = 1", "KILL QUERY 1", "DO 0"], "the rest of the script does not run")
        #expect(await session.isAlive)
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
    }

    @Test func cancellingTheTaskIsTheSame() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT n FROM huge" ? endlessRows : nil }
        let session = try await connect(server)
        let task = Task { try await session.execute("SELECT n FROM huge", options: ExecuteOptions()) }
        try await arrival(of: "SELECT n FROM huge", at: server)
        task.cancel()
        #expect(await failure { try await task.value } == .cancelled)
        try await session.ping()
        #expect(server.userStatements.contains("KILL QUERY 1"))
    }

    /// `SELECT SLEEP(100)` ends without an error when it is stopped (MySQL reference, section "Miscellaneous Functions").
    @Test func stoppedSleepCountsAsCancelled() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT SLEEP(100)" ? waiting(then: .rows([number], [["1"]])) : nil }
        let session = try await connect(server)
        async let outcome = failure { try await session.execute("SELECT SLEEP(100)", options: ExecuteOptions()) }
        try await arrival(of: "SELECT SLEEP(100)", at: server)
        await session.cancel()
        #expect(await outcome == .cancelled)
    }

    /// Reporting as cancelled a write that was made would be a lie.
    @Test func writeThatFinishedAnywayIsReported() async throws {
        let server = try await FakeServer { sql, _ in sql == "DELETE FROM t" ? waiting(then: .ok(affected: 7)) : nil }
        let session = try await connect(server)
        async let results = session.execute("DELETE FROM t", options: ExecuteOptions())
        try await arrival(of: "DELETE FROM t", at: server)
        await session.cancel()
        #expect(try await results.map(\.affectedRows) == [7])
    }

    @Test func timeout() async throws {
        let server = try await FakeServer { sql, _ in sql == "DELETE FROM t" ? waiting() : nil }
        let session = try await connect(server)
        guard case .timeout = await failure({ try await session.execute("DELETE FROM t", options: ExecuteOptions(timeout: .milliseconds(100))) }) else {
            Issue.record("no timeout")
            return
        }
        #expect(server.userStatements.contains("KILL QUERY 1"))
        try await session.ping()
        #expect(await failure { try await session.execute("DELETE FROM t", options: ExecuteOptions(timeout: .milliseconds(20))) } == .timeout("The statement took longer than 20 milliseconds and was stopped."))
    }

    /// Someone else stopped it: that is the answer of the server, not a cancellation of this user.
    @Test func killedByAnotherUser() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT 5" ? interrupted : nil }
        let session = try await connect(server)
        guard case .server(let error) = await failure({ try await session.execute("SELECT 5", options: ExecuteOptions()) }) else { Issue.record("no error"); return }
        #expect(error.code == "1317")
    }

    /// The server neither stops nor answers: the connection is given up in a bounded time.
    @Test(arguments: [("SELECT n FROM stuck", DBError?.some(.cancelled)), ("DELETE FROM stuck", nil)]) func deafServer(sql: String, expected: DBError?) async throws {
        let server = try await FakeServer { received, _ in
            if received == sql { try await Task.sleep(for: .seconds(60)) }
            return nil
        }
        let session = try await connect(server, .agent(readOnly: false), tuning: .fast)
        async let outcome = failure { try await session.execute(sql, options: ExecuteOptions()) }
        try await arrival(of: sql, at: server)
        await session.cancel()
        if let expected {
            #expect(await outcome == expected)
        } else {
            guard case .outcomeUnknown = await outcome else { Issue.record("a write that nobody confirmed"); return }
        }
        #expect(await !session.isAlive)
    }

    /// A large write takes a while to be undone. Closing the connection meanwhile would lose the transaction around it.
    @Test func waitsWhileTheServerUndoesAWrite() async throws {
        let server = try await FakeServer { sql, _ in
            guard sql == "DELETE FROM t" else { return nil }
            return .custom { peer in
                try await peer.waitForKill()
                try await Task.sleep(for: .milliseconds(2500))
                try await peer.answer(interrupted)
            }
        }
        // Enough for the order to arrive on a busy machine, and less than what the server takes.
        var tuning = MySQLSession.Tuning.fast
        (tuning.pace.patience, tuning.pace.undoPatience) = (.seconds(2), .seconds(20))
        let session = try await connect(server, tuning: tuning)
        async let outcome = failure { try await session.execute("DELETE FROM t", options: ExecuteOptions()) }
        try await arrival(of: "DELETE FROM t", at: server)
        await session.cancel()
        #expect(await outcome == .cancelled)
        #expect(await session.isAlive)
    }

    @Test func cancelWithoutAStatementDoesNothing() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        await session.cancel()
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        #expect(server.connections.count == 1)
    }

    /// A call that waits for its turn leaves the queue without touching the one that runs.
    @Test func cancelledWhileQueued() async throws {
        let server = try await FakeServer { sql, _ in
            if sql == "SELECT slow" { try await Task.sleep(for: .seconds(1)) }
            return nil
        }
        let session = try await connect(server)
        async let slow = session.execute("SELECT slow", options: ExecuteOptions())
        try await arrival(of: "SELECT slow", at: server)
        let queued = Task { try await session.execute("DELETE FROM t", options: ExecuteOptions()) }
        try await Task.sleep(for: .milliseconds(20))
        queued.cancel()
        #expect(await failure { try await queued.value } == .cancelled)
        #expect(try await slow.count == 1)
        #expect(server.userStatements == ["SELECT slow"])
    }

    @Test func closingStopsTheServerToo() async throws {
        let server = try await FakeServer { sql, _ in sql == "SELECT n FROM huge" ? waiting() : nil }
        let session = try await connect(server)
        async let outcome = failure { try await session.execute("SELECT n FROM huge", options: ExecuteOptions()) }
        try await arrival(of: "SELECT n FROM huge", at: server)
        await session.close()
        #expect(await outcome != nil)
        try await arrival(of: "KILL QUERY 1", at: server)
        #expect(await failure { try await session.execute("SELECT 1", options: ExecuteOptions()) } == .connection("The session is closed."))
    }
}
