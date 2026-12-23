import DBCore
import DBNet
import Foundation
import Network
import Synchronization

/// Where and how to connect, kept to reconnect, to change database and to send cancel requests.
struct ConnectionTarget: Sendable {
    let config: ConnectionConfig
    /// Differs from the host of `config` when a tunnel is open.
    let endpoint: HostPort
    let tlsServerName: String
    let connectTimeout: Duration

    /// Like libpq, the account name of the Mac when the connection has none.
    var user: String { config.username.flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName() }

    /// Nobody can listen on the way to a loopback address, which is also where tunnels start.
    var isLoopback: Bool {
        endpoint.host.lowercased() == "localhost" || IPv4Address(endpoint.host)?.rawValue.first == 127
            || IPv6Address(endpoint.host)?.isLoopback == true
    }

    func openStream(tls: TLSConfig? = nil, timeout: Duration? = nil) async throws -> ByteStream {
        try await ByteStream.connect(to: endpoint, tls: tls ?? config.tls, tlsServerName: tlsServerName, prelude: SSLRequestPrelude(),
                                     timeout: timeout ?? connectTimeout)
    }
}

// MARK: Servers that cannot cancel

extension ConnectionTarget {
    private struct Place: Hashable { let connection: ConnectionConfig.ID, hosts: [HostPort] }
    /// For the whole app and not for one session, because each request of an agent has its own.
    private static let ignorers = Mutex<Set<Place>>([])
    private var place: Place { Place(connection: config.id, hosts: config.hosts) }

    /// The server takes a `CancelRequest` and goes on as if nothing had happened, as RDS Proxy does.
    var ignoresCancelling: Bool { Self.ignorers.withLock { $0.contains(place) } }
    func rememberThatItIgnoresCancelling() { Self.ignorers.withLock { _ = $0.insert(place) } }
}
