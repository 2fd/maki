import DBCore
import DBLanguage
import DBNet
import Foundation
import Synchronization

/// One connection to one server. Requests go one at a time: callers wait for the reply before the next one.
final class MongoSocket: Sendable {
    struct Request: Sendable {
        let id: Int32
        fileprivate let bytes: Data
    }

    /// The server allows this much around the largest document.
    private static let commandOverhead = 16 << 10

    private let stream: ByteStream
    private let lastRequestID = Mutex(Int32(0))

    init(_ stream: ByteStream) { self.stream = stream }

    var isOpen: Bool { stream.isOpen }
    func close() { stream.close() }

    /// Fails without side effects when the command cannot be sent.
    /// - Parameter documents: The value of the field `name` of the command, sent as it is. The server measures each of them by itself.
    func request(_ command: MongoDocument, database: String, documents: (name: String, content: RawDocuments)? = nil,
                 maximumDocumentSize: Int = 16 << 20) throws(DBError) -> Request {
        var command = command
        command["$db"] = .string(database)
        let id = lastRequestID.withLock { last in
            last = last == .max ? 1 : last + 1
            return last
        }
        let bytes = try WireMessage.request(command, id: id, documents: documents)
        guard bytes.count - (documents?.content.bytes.count ?? 0) <= maximumDocumentSize + Self.commandOverhead else {
            throw .syntax(message: "The command is \(bytes.count >> 20) MB; the server accepts \(maximumDocumentSize >> 20) MB.", position: nil)
        }
        return Request(id: id, bytes: Data(bytes))
    }

    /// Sends a request and waits for its reply, whatever it says. After any error the connection is closed: the next
    /// bytes could belong to this reply.
    func exchange(_ request: Request, separatesBatch: Bool = false) async throws -> WireMessage.Reply {
        do {
            try await stream.write(request.bytes)
            let size = try WireMessage.payloadSize(header: try await stream.read(exactly: WireMessage.headerSize), replyTo: request.id)
            return try WireMessage.reply(payload: try await stream.read(exactly: size), separatesBatch: separatesBatch)
        } catch {
            close()
            throw error
        }
    }

    /// For commands of the driver itself.
    func run(_ command: MongoDocument, database: String = "admin") async throws -> MongoDocument {
        let reply = try await exchange(request(command, database: database)).document
        if let failure = ServerFailure(reply: reply) { throw failure }
        return reply
    }
}
