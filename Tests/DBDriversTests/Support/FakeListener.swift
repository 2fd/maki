import DBCore
import Foundation
import Network
import Synchronization

/// A loopback server. `serve` runs once for each connection, which closes when it returns or throws.
final class FakeListener: Sendable {
    let port: Int
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    var connectionCount: Int { connections.connections.withLock { $0.count } }

    private let listener: NWListener
    private let connections: Connections

    private final class Connections: Sendable {
        let connections = Mutex<[NWConnection]>([])
    }

    init(_ serve: @escaping @Sendable (Peer) async throws -> Void) async throws {
        let parameters = NWParameters(tls: nil)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters), connections = Connections(), queue = DispatchQueue(label: "FakeListener")
        listener.newConnectionHandler = { connection in
            connections.connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            Task {
                try? await serve(Peer(connection: connection))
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
        self.connections = connections
    }

    deinit {
        listener.cancel()
        dropConnections()
    }

    /// New ones are welcome.
    func dropConnections() { connections.connections.withLock { $0.forEach { $0.forceCancel() } } }
}

/// The server side of one connection.
struct Peer: Sendable {
    struct Ended: Error {}
    let connection: NWConnection

    func send(_ bytes: [UInt8]) { connection.send(content: Data(bytes), completion: .contentProcessed { _ in }) }
    func send(_ text: String) { send(Array(text.utf8)) }

    func read(_ count: Int) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        return try await receive(atLeast: count, atMost: count)
    }

    /// Whatever comes next.
    func readSome() async throws -> [UInt8] { try await receive(atLeast: 1, atMost: 1 << 16) }

    func readLine() async throws -> String {
        var line: [UInt8] = []
        while line.suffix(2) != [13, 10] { line += try await read(1) }
        return String(decoding: line.dropLast(2), as: UTF8.self)
    }

    private func receive(atLeast minimum: Int, atMost maximum: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, _ in
                if let data, data.count >= minimum { continuation.resume(returning: [UInt8](data)) } else { continuation.resume(throwing: Ended()) }
            }
        }
    }
}

extension FixedWidthInteger {
    var bigEndianBytes: [UInt8] { withUnsafeBytes(of: bigEndian, Array.init) }
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian, Array.init) }
    init(bigEndianBytes bytes: some Sequence<UInt8>) { self = bytes.reduce(0) { $0 << 8 | Self($1) } }
}

/// A port that was free a moment ago, so it refuses connections.
func closedPort() throws -> Int {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    var length = socklen_t(address.sin_len)
    let isBound = withUnsafeMutableBytes(of: &address) { bytes in
        bytes.withMemoryRebound(to: sockaddr.self) { bind(descriptor, $0.baseAddress, length) == 0 && getsockname(descriptor, $0.baseAddress, &length) == 0 }
    }
    guard isBound else { throw Peer.Ended() }
    return Int(UInt16(bigEndian: address.sin_port))
}
