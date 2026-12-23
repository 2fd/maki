@testable import DBPostgres
import Foundation

/// The client side of the protocol, for tests that take the place of a tool.
final class ToolClient {
    struct Message: Equatable {
        let type: Character
        let body: Data
        var text: String { String(decoding: body, as: UTF8.self) }
    }

    let socket: LocalSocket
    private(set) var parameters: [String: String] = [:]
    /// Process and secret, as they go in a cancel request.
    private(set) var key = Data()
    /// Every message, as it came.
    private(set) var received = Data()

    init(_ socket: LocalSocket) { self.socket = socket }

    static func startup(version: Int = 196_608, _ values: [String: String] = ["user": "database", "database": "app"]) -> Data {
        let body = values.sorted { $0.key < $1.key }.reduce(Bytes().int32(version)) { $0.string($1.key).string($1.value) }.int8(0)
        return Bytes().int32(body.data.count + 4).raw(body.data).data
    }

    static func cancel(_ key: Data) -> Data { Bytes().int32(key.count + 8).int32(80_877_102).raw(key).data }

    func start() async throws {
        try await socket.write(Self.startup())
        for message in try await messages() {
            let fields = Fields(message.body)
            if message.type == "S" { parameters[fields.string()] = fields.string() }
            if message.type == "K" { key = message.body }
        }
    }

    func query(_ text: String) async throws -> [Message] {
        try await send("Q", Bytes().string(text))
        return try await messages()
    }

    func send(_ type: Character, _ body: Bytes = Bytes()) async throws { try await socket.write(Bytes.message(type, body)) }

    /// Up to one of a type, which is the last one.
    func messages(until last: Character = "Z") async throws -> [Message] {
        var messages: [Message] = []
        while messages.last?.type != last {
            let head = try await socket.read(exactly: 5)
            let length = head.dropFirst().reduce(0) { $0 << 8 | Int($1) } - 4
            let body = try await socket.read(exactly: length)
            received += head + body
            messages.append(Message(type: Character(Unicode.Scalar(head[head.startIndex])), body: body))
        }
        return messages
    }

    /// The bridge closed the connection.
    var isClosed: Bool {
        get async { (try? await socket.read(upTo: 1))?.isEmpty ?? true }
    }
}
