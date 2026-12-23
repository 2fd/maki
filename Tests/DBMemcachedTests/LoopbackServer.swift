import DBCore
import Foundation
import Network
import Security
import Synchronization

struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Loopback listener. `serve` runs once per accepted connection, with its zero-based number.
final class LoopbackServer: Sendable {
    let port: Int
    private let listener: NWListener
    private let accepted: Accepted
    var endpoint: HostPort { HostPort(host: "127.0.0.1", port: port) }
    var connectionCount: Int { accepted.connections.withLock { $0.count } }

    private final class Accepted: Sendable {
        let connections = Mutex<[NWConnection]>([])
    }

    init(identity: SecIdentity? = nil, serve: @escaping @Sendable (Peer, Int) async throws -> Void) async throws {
        let queue = DispatchQueue(label: "LoopbackServer")
        let parameters: NWParameters
        if let identity {
            guard let identity = sec_identity_create(identity) else { throw TestFailure("no identity") }
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            parameters = NWParameters(tls: options)
        } else {
            parameters = .tcp
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let accepted = Accepted()
        listener.newConnectionHandler = { connection in
            let index = accepted.connections.withLock { $0.append(connection); return $0.count - 1 }
            connection.start(queue: queue)
            Task { try? await serve(Peer(connection: connection), index) }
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
        self.accepted = accepted
    }

    /// Drops every open connection, as a restart of the server would.
    func dropConnections() { accepted.connections.withLock { $0.forEach { $0.forceCancel() } } }

    deinit {
        listener.cancel()
        dropConnections()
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

    /// Empty at the end of the stream.
    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    /// Sends a FIN after what was written.
    func close() { connection.cancel() }
}

enum TestIdentity {
    /// Made with the system `openssl` for this run.
    static func make() throws -> SecIdentity {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let base = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), directoryHint: .isDirectory)
        let folder = base.appending(path: "dbmemcached-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-ec", """
            openssl req -newkey rsa:2048 -nodes -x509 -keyout key.pem -out cert.pem -days 30 -subj /CN=localhost
            openssl pkcs12 -export -inkey key.pem -in cert.pem -out identity.p12 -passout pass:test
            """]
        process.currentDirectoryURL = folder
        process.environment = ["PATH": "/usr/bin:/bin", "OPENSSL_CONF": "/private/etc/ssl/openssl.cnf"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TestFailure("openssl failed") }
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        let status = SecPKCS12Import(try Data(contentsOf: folder.appending(path: "identity.p12")) as CFData, options, &items)
        guard status == errSecSuccess, let identity = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String]
        else { throw TestFailure("PKCS12 import failed: \(status)") }
        return identity as! SecIdentity
    }
}
