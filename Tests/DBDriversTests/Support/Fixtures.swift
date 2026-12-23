import DBCore
import DBNet
import Foundation
import Testing
@testable import DBDrivers

/// A server that only exists behind the SSH host.
let hidden = HostPort(host: "db.internal", port: 7000)

func makeConfig(_ engine: Engine, at host: HostPort, tls: TLSMode = .disable, ssh: String? = nil, password: String? = nil,
                database: String? = nil) -> ConnectionConfig {
    ConnectionConfig(name: "Test", engine: engine, hosts: [host], username: engine.isSQL ? "app" : nil, password: password, database: database,
                     tls: TLSConfig(mode: tls), ssh: ssh.map { SSHConfig(host: $0) })
}

extension FakeSSH {
    /// - Parameter linger: Short, so that tests see the end of a tunnel.
    func factory(timeout: Duration = .seconds(10), tunnelTimeout: Duration = .seconds(20), linger: Duration = .milliseconds(200),
                 dns: DNSLookup = DNSLookup()) -> SessionFactory {
        SessionFactory(connectTimeout: timeout, dns: dns, tunnels: TunnelPool(executable: executable, timeout: tunnelTimeout, lingerTime: linger))
    }
}

extension DatabaseSession {
    /// The only value of the only row.
    func value(of text: String) async throws -> String? { try await execute(text, options: ExecuteOptions()).first?.rows.first?.first?.displayText }
}

/// The error of an operation that must fail with a `DBError`.
func failure(_ operation: () async throws -> some Any, sourceLocation: SourceLocation = #_sourceLocation) async throws -> DBError {
    do {
        _ = try await operation()
    } catch {
        return try #require(error as? DBError, sourceLocation: sourceLocation)
    }
    Issue.record("it did not fail", sourceLocation: sourceLocation)
    throw DBError.cancelled
}
