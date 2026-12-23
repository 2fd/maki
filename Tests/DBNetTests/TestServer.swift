import DBCore
import Foundation
import Network
import Security
import Synchronization

/// Loopback server. `serve` runs once per accepted connection, with its zero-based number.
final class TestServer: Sendable {
    /// Plaintext exchange below TLS: sends `greeting`, waits for `requestLength` bytes and answers `reply`.
    struct Prelude: Sendable {
        var greeting = Data()
        var requestLength = 0
        var reply = Data()
    }

    let port: Int
    private let listener: NWListener
    private let accepted: Accepted
    /// In DER, the ones that clients showed.
    var clientCertificates: [Data] { accepted.certificates.withLock { $0 } }
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    var connectionCount: Int { accepted.connections.withLock { $0.count } }

    private final class Accepted: Sendable {
        let connections = Mutex<[NWConnection]>([])
        let certificates = Mutex<[Data]>([])
    }

    /// - Parameters:
    ///   - needsClientCertificate: Any one is good, and without one the handshake fails.
    ///   - applicationProtocols: For ALPN.
    init(identity: SecIdentity? = nil, prelude: Prelude? = nil, needsClientCertificate: Bool = false, applicationProtocols: [String] = [],
         serve: @escaping @Sendable (Peer, Int) async throws -> Void) async throws {
        let queue = DispatchQueue(label: "TestServer")
        let accepted = Accepted()
        let parameters = NWParameters(tls: nil)
        var protocols: [NWProtocolOptions] = []
        if let identity {
            guard let identity = sec_identity_create(identity) else { throw TestFailure("no identity") }
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            for name in applicationProtocols { sec_protocol_options_add_tls_application_protocol(options.securityProtocolOptions, name) }
            if needsClientCertificate {
                sec_protocol_options_set_peer_authentication_required(options.securityProtocolOptions, true)
                sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, trust, complete in
                    let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate] ?? []
                    accepted.certificates.withLock { $0 = chain.map { SecCertificateCopyData($0) as Data } }
                    complete(!chain.isEmpty)
                }, queue)
            }
            protocols.append(options)
        }
        if let prelude {
            let options = NWProtocolFramer.Options(definition: ServerPreludeFramer.definition)
            options["prelude"] = prelude
            protocols.append(options)
        }
        parameters.defaultProtocolStack.applicationProtocols = protocols
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            let index = accepted.connections.withLock { $0.append(connection); return $0.count - 1 }
            connection.start(queue: queue)
            Task { try? await serve(Peer(connection: connection), index) }
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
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
        self.accepted = accepted
        self.port = port
    }

    deinit {
        listener.cancel()
        accepted.connections.withLock { $0.forEach { $0.forceCancel() } }
    }
}

/// The server side of one connection.
struct Peer: Sendable {
    let connection: NWConnection

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func send(_ text: String) async throws { try await send(Data(text.utf8)) }

    /// Empty at the end of the stream.
    func receive(atLeast minimum: Int = 1) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: 1 << 20) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    func echo() async throws {
        while case let data = try await receive(), !data.isEmpty { try await send(data) }
    }

    /// Sends a FIN after what was written.
    func close() { connection.cancel() }
    func reset() { connection.forceCancel() }
}

private final class ServerPreludeFramer: NWProtocolFramerImplementation {
    static let label = "TestServerPrelude"
    static let definition = NWProtocolFramer.Definition(implementation: ServerPreludeFramer.self)
    private let prelude: TestServer.Prelude

    init(framer: NWProtocolFramer.Instance) { prelude = framer.options["prelude"] as? TestServer.Prelude ?? .init() }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        if !prelude.greeting.isEmpty { framer.writeOutput(data: prelude.greeting) }
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        let length = prelude.requestLength
        var isDone = false
        _ = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { bytes, _ in
            guard let bytes, bytes.count == length else { return 0 }
            isDone = true
            return length
        }
        guard isDone else { return length }
        if !prelude.reply.isEmpty { framer.writeOutput(data: prelude.reply) }
        framer.markReady()
        // The client may have started TLS in the same segment.
        var rest = 0
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, _ in
            rest = bytes?.count ?? 0
            return 0
        }
        if rest > 0 { _ = framer.deliverInputNoCopy(length: rest, message: .init(instance: framer), isComplete: false) }
        framer.passThroughInput()
        framer.passThroughOutput()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {}
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
