import DBCore
import DBNet
import Foundation

/// One connection: messages over a stream, and what the server said about itself. Confined to the actor of its session.
final class PostgresConnection {
    let stream: ByteStream
    /// To the server at the other end.
    let route: ServerRoute
    private(set) var transaction = TransactionStatus.idle
    private(set) var backendKey: BackendKey?
    private(set) var lastUsed = ContinuousClock.now
    /// What the server says about itself.
    private(set) var parameters: [String: String] = [:]
    private var frames = FrameBuffer()

    private static let readSize = 256 << 10
    /// More than any server reports. It decides what they are, so it could fill the memory.
    private static let maximumParameters = 200, maximumValue = 4096

    init(stream: ByteStream, route: ServerRoute) {
        self.stream = stream
        self.route = route
    }

    var isOpen: Bool { stream.isOpen }
    /// Without a key there is no way to stop a statement but to leave. RDS Proxy gives one, and ignores the requests.
    var canCancel: Bool { backendKey != nil && !route.service.isRDSProxy }
    /// Something that may give each transaction another session of the server, as far as its address or itself say.
    var pooler: TransactionPooler? { TransactionPooler(route.server.server, parameters: parameters) }
    var serverVersion: String? { parameters["server_version"] }
    var hasStandardStrings: Bool { parameters["standard_conforming_strings"] != "off" }
    /// False after the user changed `client_encoding`: any text sent from then on would be misread.
    var speaksUTF8: Bool { ["UTF8", "UTF-8", "UNICODE", nil].contains(parameters["client_encoding"]?.uppercased()) }

    nonisolated(nonsending) func send(_ messages: Data) async throws {
        lastUsed = .now
        try await stream.write(messages)
    }

    /// The next message of any kind. The previous one must not be in use any more.
    nonisolated(nonsending) func receive() async throws -> BackendMessage {
        while true {
            if let frame = try frames.next() {
                let message = try BackendMessage(type: frame.type, body: frame.body)
                note(message)
                return message
            }
            // What already arrived comes without suspending. A server that sends faster than this reads would hold the actor of
            // the session forever, and with it every cancellation and time limit.
            await Task.yield()
            frames.append(try await stream.read(upTo: Self.readSize))
        }
    }

    private func note(_ message: BackendMessage) {
        switch message {
        case .parameterStatus(let name, let value): note(name, value)
        case .backendKey(let key): backendKey = key
        case .readyForQuery(let status):
            transaction = status
            lastUsed = .now
        default: break
        }
    }

    private func note(_ name: String, _ value: String) {
        guard name.utf8.count + value.utf8.count <= Self.maximumValue, parameters.count < Self.maximumParameters || parameters[name] != nil else { return }
        parameters[name] = value
    }

    // MARK: Lending the stream

    /// What arrived and was not read yet, for somebody else to go on from there.
    func takeUnread() -> Data { frames.takeRest() }

    /// Goes on after somebody else used the stream and left it between two messages.
    func resume(_ status: TransactionStatus, changed: [String: String]) {
        for (name, value) in changed { note(name, value) }
        note(.readyForQuery(status))
    }

    // MARK: Closing

    func close() { stream.close() }

    /// For the transactions of this module, which end with the connection and are nothing that the user lost.
    func abandonTransaction() {
        stream.close()
        transaction = .idle
    }

    /// Says goodbye, so that the server does not log a dropped connection.
    nonisolated(nonsending) func terminate() async {
        try? await stream.write(FrontendMessage.terminate)
        stream.close()
    }
}
