import DBCore
import Foundation
import Synchronization
import System
import Testing
@testable import DBMySQL

private let text = FakeColumn(name: "x", type: 252)
private let row = FakeWire.row([.text(String(repeating: "x", count: 1000))])
private let orders = FakeShop.Table(name: "orders", columns: [("x", "text", "")], wire: [text], definition: "CREATE TABLE `orders` (`x` text)")

/// A database whose table answers in another way.
private func shop(_ answer: FakeReply) -> FakeShop {
    FakeShop(tables: [orders], override: { sql, _ in sql.hasPrefix("SELECT `x` FROM `orders`") ? answer : nil })
}

/// Rows without an end, until a `KILL QUERY` arrives.
private let endlessRows = FakeReply.custom { peer in
    try await peer.send(peer.head([text]))
    while !peer.takeKill() { try await peer.send(Array(repeating: row, count: 50)) }
    try await peer.answer(.error(1317, "Query execution was interrupted", state: "70100"))
}

private func answer(_ packets: [[UInt8]]) -> FakeReply { .custom { try await $0.send($0.head([text]) + packets) } }

/// The rows of a table go through the connection to the file. Whatever happens on the way, the connection is in step or closed.
@Suite(.timeLimit(.minutes(1))) struct DumpStreamTests {
    /// Cancels once some rows are in the file.
    private func cancelled(by cancel: @escaping @Sendable (Task<DumpReport, any Error>, MySQLSession) async -> Void) async throws -> FakeServer {
        let server = try await shop(endlessRows).start(), session = try await connect(server, .agent(readOnly: true))
        let file = try ScratchFile(), (signs, signal) = AsyncStream.makeStream(of: Void.self)
        let work = Task { try await session.dump(DumpRequest(format: .sql), to: DumpWriter(file.descriptor)) { if $0.current?.contains(" rows") == true { signal.yield() } } }
        for await _ in signs.prefix(1) {}
        await cancel(work, session)
        #expect(await failure { try await work.value } == .cancelled)
        #expect(try !file.text.contains("Dump completed"))
        // The rows that were left did not become the answer to something else.
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        return server
    }

    @Test func cancellingTheTask() async throws {
        let server = try await cancelled { work, _ in work.cancel() }
        #expect(server.statements.contains("KILL QUERY 1"))
        #expect(server.statements.contains(FakeServer.reset))
        #expect(server.connections.count == 2, "one of them for KILL")
    }

    @Test func cancellingTheSession() async throws {
        let server = try await cancelled { _, session in await session.cancel() }
        #expect(server.statements.contains("KILL QUERY 1"))
    }

    @Test func aFileThatCannotBeWritten() async throws {
        let server = try await shop(endlessRows).start(), session = try await connect(server)
        let full = try FileDescriptor.open("/dev/null", .readOnly)
        defer { try? full.close() }
        guard case .file = await failure({ try await session.dump(DumpRequest(format: .sql), to: DumpWriter(full)) { _ in } }) else { Issue.record("no error"); return }
        #expect(server.statements.contains("KILL QUERY 1"), "nobody wants the rest of the rows")
        #expect(try await session.execute("SELECT 1", options: ExecuteOptions()).count == 1)
        #expect(server.connections.count == 2)
    }

    @Test func theServerFailsHalfway() async throws {
        let server = try await shop(answer([row, FakeWire.error(1205, "Lock wait timeout exceeded")])).start(), session = try await connect(server)
        #expect(await failure { try await dump(session) } == .server(ServerError(message: "“orders” could not be copied. Lock wait timeout exceeded", code: "1205")))
        try await session.ping()
    }

    @Test func theTableChangesMeanwhile() async throws {
        let server = try await shop(.error(1412, "Table definition has changed, please retry transaction")).start()
        #expect(await failure { try await dump(try await connect(server)) }?.localizedDescription
            == "“orders” could not be copied. Table definition has changed, please retry transaction. Somebody changed the table during the copy. Try again. (1412)")
    }

    @Test func theConnectionIsLostHalfway() async throws {
        let server = try await shop(.custom { peer in
            try await peer.send(peer.head([text]) + [row])
            peer.close()
        }).start()
        let session = try await connect(server)
        guard case .connection = await failure({ try await dump(session) }) else { Issue.record("no error"); return }
        #expect(await !session.isAlive)
    }

    @Test(arguments: [
        [[UInt8]](), [[0x05, 0x61]], [[0x01, 0x61, 0x61]], [[0xFC]], [[0xFD, 0xFF, 0xFF, 0xFF, 0x61]], [FakeWire.integer(UInt64.max) + [0x61, 0x61]],
    ].dropFirst()) func rowsThatAreNot(packets: [[UInt8]]) async throws {
        let server = try await shop(.custom { peer in try await peer.send(peer.head([text]) + packets + [peer.end(status: 2)]) }).start()
        guard case .protocolViolation = await failure({ try await dump(try await connect(server)) }) else { Issue.record("no error"); return }
    }

    @Test func anAnswerWithoutRows() async throws {
        for reply in [FakeReply.ok(), .rows([text, text], [["a", "b"]]), .resultSets([([text], [["a"]])]), .custom { try await $0.send([0xFB, 0x61]) }] {
            let server = try await shop(reply).start(), session = try await connect(server)
            guard case .protocolViolation = await failure({ try await dump(session) }) else { Issue.record("no error for \(reply)"); return }
        }
    }

    /// While the disk is slow, the server waits: the rows do not pile up in memory.
    @Test func theServerWaitsForTheFile() async throws {
        let batch = Array(repeating: FakeWire.row([.text(String(repeating: "x", count: 100_000))]), count: 10), sent = Mutex(0)
        let server = try await shop(.custom { peer in
            try await peer.send(peer.head([text]))
            while !peer.takeKill() {
                try await peer.send(batch)
                sent.withLock { $0 += 1 }
            }
            try await peer.answer(.error(1317, "Query execution was interrupted", state: "70100"))
        }).start()
        let session = try await connect(server), nowhere = try FileDescriptor.open("/dev/null", .writeOnly)
        defer { try? nowhere.close() }
        let work = Task {
            try await session.dump(DumpRequest(format: .sql), to: DumpWriter(nowhere)) { now in
                guard now.current?.contains(" rows") == true, now.bytes < 1 << 20 else { return }
                // A disk that takes its time.
                var last = -1
                while sent.withLock({ $0 }) != last {
                    last = sent.withLock { $0 }
                    usleep(100_000)
                }
            }
        }
        while !work.isCancelled {
            try await Task.sleep(for: .milliseconds(20))
            if sent.withLock({ $0 }) > 0 { try await Task.sleep(for: .milliseconds(400)); work.cancel() }
        }
        #expect(await failure { try await work.value } == .cancelled)
        #expect(sent.withLock { $0 } < 100, "of 1 MB each")
    }
}
