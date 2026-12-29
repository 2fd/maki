import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// The MCP server against the real server and broker of the app, with stubs around them (MCP-1).
struct MCPServerTests {
    // MARK: Protocol

    @Test func aModernClientNeedsNoHandshake() async throws {
        let client = MCPTestClient(.thatMustNotBeUsed)
        client.send(1, "server/discover")
        client.send("two", "tools/list")
        let discovery = try #require(try await client.reply(1)["result"])
        #expect(discovery["supportedVersions"] == ["2026-07-28"] && discovery["resultType"] == "complete" && discovery["capabilities"] == ["tools": [:]])
        #expect(discovery["instructions"]?.string == MCPTexts.instructions && discovery["ttlMs"] != nil && discovery["cacheScope"] != nil)
        #expect(discovery["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"]?.string == AppIdentity.cliName)
        let list = try #require(try await client.reply("two")["result"])
        guard case .array(let tools)? = list["tools"] else { return #expect(Bool(false)) }
        #expect(tools.map { $0["name"] } == ["connections", "schema", "query"] && list["resultType"] == "complete")
    }

    @Test(arguments: [("2025-11-25", "2025-11-25"), ("2025-06-18", "2025-06-18"), ("2024-11-05", "2024-11-05"), ("2025-03-26", "2025-11-25"), ("2099-01-01", "2025-11-25")])
    func anOlderClientStartsWithInitialize(asked: String, agreed: String) async throws {
        let client = MCPTestClient(.thatMustNotBeUsed)
        client.send(0, "initialize", ["protocolVersion": .string(asked), "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]], meta: nil)
        client.send(nil, "notifications/initialized", meta: nil)
        client.send(1, "ping", meta: nil)
        client.send(2, "tools/list", meta: nil)
        let result = try #require(try await client.reply(0)["result"])
        #expect(result["protocolVersion"] == .string(agreed) && result["serverInfo"]?["version"]?.string == AppIdentity.version && result["instructions"] != nil)
        #expect(try await client.reply(1)["result"] == [:])
        #expect(try await client.reply(2)["result"]?.object?.keys.sorted() == ["tools"])
    }

    /// Claude Code asks for `server/discover` first, and the answer decides what it speaks.
    @Test func whatCannotBeAttended() async throws {
        let client = MCPTestClient(.thatMustNotBeUsed)
        client.send(1, "server/discover", meta: ["io.modelcontextprotocol/protocolVersion": "2099-01-01", "io.modelcontextprotocol/clientCapabilities": [:]])
        client.send(2, "tools/list", meta: nil)
        client.send(3, "tools/list", meta: ["io.modelcontextprotocol/protocolVersion": "2026-07-28"])
        client.send(4, "resources/list")
        client.send(5, "tools/call", ["name": "dump"])
        client.send(6, "tools/call", ["name": "query", "arguments": []])
        let version = try #require(try await client.reply(1)["error"])
        #expect(version["code"] == -32022 && version["data"] == ["supported": ["2026-07-28"], "requested": "2099-01-01"])
        for (id, code) in [(2, -32602), (3, -32602), (4, -32601), (5, -32602), (6, -32602)] as [(Int64, Int64)] { #expect(try await client.reply(.int(id))["error"]?["code"] == .int(code), "\(id)") }

        client.write("{nonsense")
        client.write("[]")
        client.write(#"{"jsonrpc":"2.0","id":null,"method":"tools/list"}"#)
        client.write(#"{"jsonrpc":"2.0","id":9,"result":{}}"#)
        client.write("")
        client.send(nil, "notifications/unknown")
        client.send(10, "tools/list")
        _ = try await client.reply(10)
        #expect(client.messages.filter { $0["id"] == nil }.map { $0["error"]?["code"] } == [-32700, -32600, -32600])
        #expect(client.messages.allSatisfy { $0["jsonrpc"] == "2.0" })
    }

    @Test func aLineThatIsTooLongDoesNotFillTheMemory() async throws {
        let file = try TemporaryFile(String(repeating: "x", count: 300_000) + "\n{}\n\n" + String(repeating: "y", count: 11) + "\nlast")
        var lines: [MCPInput.Line] = []
        for await line in MCPInput.lines(of: file.descriptor, limit: 10) { lines.append(line) }
        #expect(lines == [.tooLong, .message(Data("{}".utf8)), .tooLong])
    }

    // MARK: Calls

    @Test func anApprovedQuery() async throws {
        let harness = Harness()
        let client = MCPTestClient(harness.client)
        client.query(1)
        let asked = try await harness.authority.window.question()
        #expect(asked.reason == "To see" && asked.operation == .query(statement: "SELECT 1") && asked.rowLimit == MCPTool.rowLimits.query)
        #expect(!client.messages.contains { $0["id"] == 1 })
        try await harness.authority.approve()
        let text = try #require(try await client.texts(1).first)
        #expect(try JSONValue(parsing: Data(text.utf8))["rows"] == [["n": 1]])
        let progress = client.messages.filter { $0["method"] == "notifications/progress" }.compactMap { $0["params"] }
        #expect(progress.allSatisfy { $0["progressToken"] == "token" } && progress.compactMap { $0["progress"]?.integer } == Array(1...progress.count))
        #expect(progress.first?["message"]?.string?.hasPrefix("Waiting for the user to approve it") == true)
        #expect(client.messages.last?["id"] == 1)
    }

    @Test func theOtherTools() async throws {
        let harness = Harness([Harness.connection("shop"), Harness.connection("hidden", access: .off)])
        harness.authority.approveAll()
        harness.sessions.set(structure: ObjectStructure(ref: ObjectRef(name: "users"), columns: [ColumnInfo(name: "id", typeName: "int8", kind: .integer)]))
        let client = MCPTestClient(harness.client)
        client.call(1, "connections", [:])
        let list = try #require(try await client.texts(1).first)
        #expect(list.contains("\"alias\": \"shop\"") && !list.contains("hidden") && !list.contains(Harness.secret) && harness.authority.window.questions.isEmpty)
        client.call(2, "schema", ["connection": "shop", "object": "users", "reason": "Learn it", "limit": .double(7), "database": .null])
        guard case .array(let parts) = try JSONValue(parsing: Data(try #require(try await client.texts(2).first).utf8)) else { return #expect(Bool(false)) }
        #expect(parts.first?["command"] == "columns")
        #expect(harness.authority.window.questions.first?.operation == .schema(object: "users") && harness.authority.window.questions.first?.reason == "Learn it")
    }

    @Test(arguments: [
        ["connection": "shop", "statement": "SELECT 1"], ["connection": "shop", "statement": "SELECT 1", "reason": " "], ["connection": "shop", "reason": "x"],
        ["connection": "shop", "statement": "SELECT 1", "reason": "x", "limit": 0], ["connection": "shop", "statement": "SELECT 1", "reason": "x", "limit": "5"],
        ["connection": "shop", "statement": "SELECT 1", "reason": "x", "timeout": 181], ["connection": "shop", "statement": "SELECT 1", "reason": "x", "no_transaction": "yes"],
        ["connection": "shop", "statement": "SELECT 1", "reason": "x", "s3cret": 1], ["connection": "postgres://me:s3cret@db/x", "statement": "SELECT 1", "reason": "x"],
    ] as [[String: JSONValue]])
    func mistakesReachNobody(_ arguments: [String: JSONValue]) async throws {
        let client = MCPTestClient(.thatMustNotBeUsed)
        client.call(1, "query", arguments)
        let failure = try await client.failure(1)
        #expect(failure.code == "usage" && failure.next == MCPTexts.nextAfterMistake && !failure.message.contains("s3cret"))
    }

    @Test func refusalsKeepTheirMeaning() async throws {
        let harness = Harness()
        harness.authority.window.answer { _ in .denied(.deniedByUser) }
        let client = MCPTestClient(harness.client)
        client.query(1)
        let denied = try await client.failure(1)
        #expect(denied.code == "denied" && denied.next.hasPrefix("Stop."))
        client.query(2, "DELETE FROM users")
        #expect(try await client.failure(2).code == "blocked_by_policy")
        client.call(3, "query", ["connection": "nope", "statement": "SELECT 1", "reason": "x"])
        #expect(try await client.failure(3).code == "connection_not_found")
        // The same statement again is a decision of the user, and nothing here takes it from them.
        client.query(4)
        #expect(try await client.failure(4).code == "denied" && harness.authority.window.questions.count == 2)
    }

    @Test func aClosedAppIsOpened() async throws {
        let opened = Mutex(0)
        let client = MCPTestClient(.ofAClosedApp) { opened.withLock { $0 += 1 }; return false }
        client.query(1)
        #expect(try await client.failure(1).code == "app_not_running" && opened.withLock { $0 } == 1)
    }

    @Test func aLongReplyIsCut() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in [ResultSet(columns: [ResultColumn(name: "t")], rows: Array(repeating: [.text(String(repeating: "x", count: 1_000))], count: 90))] }
        let client = MCPTestClient(harness.client)
        client.query(1)
        let texts = try await client.texts(1)
        #expect(texts.count == 2 && texts[0].utf8.count < 60_000 && texts[0].contains("\"truncated\": true") && texts[1].contains("size limit"))
    }

    // MARK: Callers that leave

    /// The request leaves the screen, and nothing runs.
    @Test func aCancelledCallIsTakenBack() async throws {
        let harness = Harness()
        let client = MCPTestClient(harness.client)
        client.query(1)
        _ = try await harness.authority.window.question()
        client.cancel(99)
        client.cancel(1)
        try await eventually("the window is closed") { harness.authority.window.cancelledCount == 1 }
        try await eventually("it is in the log") { harness.audit.records.first?.outcome == .denied(.requesterDisconnected) }
        // It did not run, so nothing stops another try.
        client.query(2)
        _ = try await harness.authority.window.question(1)
        try await harness.authority.approve(1)
        _ = try await client.texts(2)
        #expect(!client.messages.contains { $0["id"] == 1 })
        #expect(harness.sessions.opened.count == 1)
    }

    @Test func aClientThatClosesLeavesNothingBehind() async throws {
        let harness = Harness()
        let client = MCPTestClient(harness.client)
        client.query(1)
        _ = try await harness.authority.window.question()
        client.leave()
        await client.server.value
        #expect(harness.authority.window.openCount == 0 && client.messages.allSatisfy { $0["id"] == nil })
    }

    /// The client would give up a little later, and its agent would only know that the time ended.
    @Test func aCallEndsBeforeItsClientGivesUp() async throws {
        let harness = Harness()
        let client = MCPTestClient(harness.client, limits: .init(call: .milliseconds(300), progress: .milliseconds(50)))
        client.query(1)
        let failure = try await client.failure(1)
        #expect(failure.code == "expired" && failure.next.hasPrefix("Stop.") && failure.message.contains("nothing was run"))
        #expect(harness.authority.window.openCount == 0 && harness.authority.window.cancelledCount == 1)
        #expect(client.messages.count(where: { $0["method"] == "notifications/progress" }) >= 2)
    }

    /// It was approved, and then the client left: a blind repetition would do it twice.
    @Test func aStatementThatMayHaveRunIsNotRepeatedBlindly() async throws {
        let app = AgentClient.ofAnApp(says: [.progress(.waitingForApproval, limit: .seconds(60)), .progress(.running, limit: .seconds(60))], onceItLeaves: [])
        let client = MCPTestClient(app)
        client.query(1, "UPDATE a SET b = 1 WHERE c = 2")
        try await eventually("it runs") { client.messages.contains { $0["params"]?["message"] == "Running" } }
        client.cancel(1)
        // The next one waits until the first one ended.
        try await Task.sleep(for: .milliseconds(300))
        client.call(2, "query", ["connection": "shop", "statement": "UPDATE a SET b = 1 WHERE c = 2", "reason": "Another reason", "limit": 5])
        let failure = try await client.failure(2)
        #expect(failure.code == "outcome_unknown" && failure.message.contains("This one was not sent") && failure.next.contains("Check with a read"))
        // The agent knows it now.
        client.query(3, "UPDATE a SET b = 1 WHERE c = 2")
        try await eventually("it is sent") { client.messages.count(where: { $0["params"]?["message"] == "Running" }) == 2 }
        #expect(!client.messages.contains { $0["id"] == 1 })
    }
}
