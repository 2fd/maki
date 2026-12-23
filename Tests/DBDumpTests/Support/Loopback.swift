import DBCore
import Foundation
import Network
import Synchronization

/// A loopback server. `serve` runs once for each connection, which closes when it returns or throws.
final class Loopback: Sendable {
    let port: Int
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    /// Connections that are open now.
    var openCount: Int { box.state.withLock { $0.open } }
    var totalCount: Int { box.state.withLock { $0.connections.count } }

    private final class Box: Sendable { let state = Mutex<(connections: [NWConnection], open: Int)>(([], 0)) }
    private let box = Box()
    private let listener: NWListener

    init(_ serve: @escaping @Sendable (Peer) async throws -> Void) async throws {
        let parameters = NWParameters(tls: nil), box = box, queue = DispatchQueue(label: "Loopback")
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            box.state.withLock { $0.connections.append(connection); $0.open += 1 }
            connection.start(queue: queue)
            Task {
                try? await serve(Peer(connection: connection))
                box.state.withLock { $0.open -= 1 }
                // After everything that was sent.
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener?.port?.rawValue ?? 0))
                case .failed(let error), .waiting(let error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
    }

    deinit {
        listener.cancel()
        dropConnections()
    }

    func dropConnections() { box.state.withLock { $0.connections.forEach { $0.forceCancel() } } }
}

/// The server side of one connection.
struct Peer: Sendable {
    struct Ended: Error {}
    let connection: NWConnection

    func send(_ bytes: some Sequence<UInt8>) { connection.send(content: Data(bytes), completion: .contentProcessed { _ in }) }
    func send(_ text: String) { send(text.utf8) }

    func read(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, data.count == count { continuation.resume(returning: data) } else { continuation.resume(throwing: Ended()) }
            }
        }
    }

    func readLine() async throws -> String {
        var line = Data()
        while line.suffix(2) != Data([13, 10]) { line += try await read(1) }
        return String(decoding: line.dropLast(2), as: UTF8.self)
    }
}

extension FixedWidthInteger {
    var bigEndianBytes: [UInt8] { withUnsafeBytes(of: bigEndian, Array.init) }
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian, Array.init) }
    init(bigEndianBytes bytes: some Sequence<UInt8>) { self = bytes.reduce(0) { $0 << 8 | Self($1) } }
}
