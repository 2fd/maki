import DBCore
import DBMemcached
import Foundation
import Synchronization

extension MemcachedSession {
    static func open(_ endpoint: HostPort, purpose: SessionPurpose = .interactive(readOnly: false), tls: TLSMode = .disable,
                     timeout: Duration = .seconds(10)) async throws -> MemcachedSession {
        let config = ConnectionConfig(name: "test", engine: .memcached, hosts: [endpoint], tls: TLSConfig(mode: tls))
        return try await connect(config: config, purpose: purpose, endpoint: endpoint, tlsServerName: endpoint.host, connectTimeout: timeout)
    }

    /// Runs one command.
    func run(_ command: String, limit: Int? = nil, timeout: Duration? = .seconds(20)) async throws -> ResultSet {
        let results = try await execute(command, options: ExecuteOptions(rowLimit: limit, timeout: timeout))
        guard results.count == 1 else { throw TestFailure("\(results.count) results") }
        return results[0]
    }
}

/// The error of `body`; `nil` when it does not throw a `DBError`.
func failure<Value>(isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> Value) async -> DBError? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error as? DBError
    }
}

extension DBError {
    var kind: String { String(describing: self).prefix { $0 != "(" }.description }
}

/// Answers the `version` that starts every connection, and then `reply` to whatever comes next. Keeps what it received.
final class ScriptedServer: Sendable {
    private let server: LoopbackServer
    private let log: Log
    private final class Log: Sendable { let bytes = Mutex(Data()) }

    var endpoint: HostPort { server.endpoint }
    var connectionCount: Int { server.connectionCount }
    /// Everything after the first `version`.
    var received: String { String(decoding: log.bytes.withLock { $0 }.dropFirst("version\r\n".utf8.count), as: UTF8.self) }

    init(version: String = "1.6.21", reply: Data, thenCloses: Bool = false) async throws {
        let log = Log()
        self.log = log
        server = try await LoopbackServer { peer, _ in
            var isGreeted = false
            while case let data = try await peer.receive(), !data.isEmpty {
                log.bytes.withLock { $0.append(data) }
                if isGreeted {
                    if !reply.isEmpty { try await peer.send(reply) }
                    if thenCloses { return peer.close() }
                } else {
                    isGreeted = true
                    try await peer.send(Data("VERSION \(version)\r\n".utf8))
                }
            }
        }
    }

    convenience init(version: String = "1.6.21", reply: String, thenCloses: Bool = false) async throws {
        try await self.init(version: version, reply: Data(reply.utf8), thenCloses: thenCloses)
    }
}

/// Waits for something that another task does.
func eventually(_ condition: () async -> Bool) async throws {
    for _ in 0..<500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw TestFailure("nothing happened in 5 seconds")
}
