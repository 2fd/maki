import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// A client at the other end of the streams of the server.
final class MCPTestClient: Sendable {
    let server: Task<Void, Never>
    private let writer: Mutex<Int32?>
    private let received = Mutex<[JSONValue]>([])

    init(_ client: AgentClient, limits: MCPServer.Limits = .init(), openApp: @escaping @Sendable () async -> Bool = { Issue.record("The app was opened"); return false }) {
        var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
        precondition(pipe(&input) == 0 && pipe(&output) == 0)
        writer = Mutex(input[1])
        let ends = (input[0], output[1])
        let server = MCPServer(caller: AppCaller(client: client, openApp: openApp), input: ends.0, output: ends.1, limits: limits)
        self.server = Task {
            await server.run()
            close(ends.0)
            close(ends.1)
        }
        let reader = output[0]
        Task { [weak self] in
            for await line in MCPInput.lines(of: reader, limit: .max) {
                guard case .message(let data) = line, let message = try? JSONValue(parsing: data) else {
                    Issue.record("The server wrote something that is not a message")
                    continue
                }
                self?.received.withLock { $0.append(message) }
            }
            close(reader)
        }
    }

    deinit { leave() }

    var messages: [JSONValue] { received.withLock { $0 } }

    func write(_ text: String) { writer.withLock { if let descriptor = $0 { try? Streams.write(text + "\n", to: descriptor) } } }

    /// Closes the standard input of the server.
    func leave() {
        writer.withLock {
            if let descriptor = $0 { close(descriptor) }
            $0 = nil
        }
    }

    static let meta: JSONValue = ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [:], "progressToken": "token"]

    func send(_ id: JSONValue?, _ method: String, _ parameters: [String: JSONValue] = [:], meta: JSONValue? = MCPTestClient.meta) {
        var parameters = parameters
        parameters["_meta"] = meta
        var message: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method), "params": .object(parameters)]
        message["id"] = id
        write(JSONValue.object(message).line)
    }

    func call(_ id: JSONValue, _ tool: String, _ arguments: [String: JSONValue]) { send(id, "tools/call", ["name": .string(tool), "arguments": .object(arguments)]) }
    func query(_ id: JSONValue, _ statement: String = "SELECT 1") { call(id, "query", ["connection": "shop", "statement": .string(statement), "reason": "To see"]) }
    func cancel(_ id: JSONValue) { send(nil, "notifications/cancelled", ["requestId": id]) }

    func reply(_ id: JSONValue) async throws -> JSONValue {
        try await eventually("there is a reply to \(id)") { self.messages.contains { $0["id"] == id } }
        return try #require(messages.first { $0["id"] == id })
    }

    /// The texts of the result of a tool.
    func texts(_ id: JSONValue, isError: Bool = false) async throws -> [String] {
        let result = try #require(try await reply(id)["result"])
        #expect(result["isError"] == .bool(isError))
        guard case .array(let content)? = result["content"] else { return [] }
        return content.compactMap { $0["text"]?.string }
    }

    func failure(_ id: JSONValue) async throws -> (code: String, message: String, next: String) {
        let document = try JSONValue(parsing: Data(try #require(try await texts(id, isError: true).first).utf8))
        return (try #require(document["error"]?["code"]?.string), try #require(document["error"]?["message"]?.string), try #require(document["next"]?.string))
    }
}
