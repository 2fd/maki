import DBCore
import Foundation

/// A server and where to reach it: `host` and `hostaddr` of libpq (PG-2).
public struct ServerAddress: Sendable, Hashable, CustomStringConvertible {
    /// For TLS (`tlsServerName`), for the login and for people.
    public var server: HostPort
    /// Numeric. `nil` looks the name of the server up.
    public var address: String?

    public init(_ server: HostPort, address: String? = nil) { self.server = server; self.address = address }

    /// Where to connect.
    public var endpoint: HostPort { HostPort(host: address ?? server.host, port: server.port) }
    public var description: String { server.description }

    /// - Parameter hostaddr: As written: one address for each server, with commas. One can be empty.
    /// - Throws: Rather than leave an address out, which would connect to another server.
    public static func list(_ servers: [HostPort], hostaddr: String?) throws(DBError) -> [ServerAddress] {
        guard let hostaddr, !hostaddr.isEmpty else { return servers.map { ServerAddress($0) } }
        let addresses = hostaddr.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard addresses.count == servers.count else {
            throw .connection("“hostaddr” has \(addresses.count) addresses for \(servers.count) hosts. It needs one for each.")
        }
        var result: [ServerAddress] = []
        for (server, address) in zip(servers, addresses) {
            guard address.isEmpty || IPAddress(address) != nil else { throw .connection("“hostaddr” only takes IP addresses.") }
            // The path would hide where the login goes, and nothing asks for TLS in a socket.
            guard address.isEmpty || !server.isSocket else { throw .connection("A Unix socket has no address. Remove “hostaddr”, or type the name of the server as the host.") }
            result.append(ServerAddress(server, address: address.isEmpty ? nil : address))
        }
        return result
    }
}

/// Finds the server to use among the ones of a connection, in their order, as libpq does with `target_session_attrs` (PG-2).
public enum ServerSearch {
    /// What the driver says of a server after logging in.
    public enum Fit: Sendable, Hashable {
        case good
        /// Only when no other is good, as with `prefer-standby`.
        case lastResort
        /// With the reason, for the error.
        case wrong(String)
    }

    /// `connect_timeout` is for each server, and it counts in `connect`.
    ///
    /// The next one is only tried when a server cannot be reached or does not fit. A wrong password or certificate stops the search: trying
    /// more servers would hide the problem, and could lock the user out.
    /// - Parameters:
    ///   - close: For every session that is not the result.
    /// - Throws: The error of the server if there is only one, or a `DBError.connection` with the ones of all.
    public static func connect<Session: Sendable>(
        to servers: [ServerAddress], connect: (ServerAddress) async throws -> Session, check: (Session) async throws -> Fit = { _ in .good },
        close: (Session) async -> Void
    ) async throws -> (session: Session, server: ServerAddress) {
        var problems: [(server: ServerAddress, error: DBError)] = []
        var spare: (session: Session, server: ServerAddress)?
        do {
            for server in servers {
                if Task.isCancelled { throw DBError.cancelled }
                do {
                    let session = try await connect(server)
                    let fit: Fit
                    do { fit = try await check(session) } catch {
                        await close(session)
                        throw error
                    }
                    switch fit {
                    case .good:
                        if let spare { await close(spare.session) }
                        return (session, server)
                    case .lastResort where spare == nil:
                        spare = (session, server)
                    case .lastResort:
                        await close(session)
                    case .wrong(let reason):
                        await close(session)
                        problems.append((server, .connection(reason)))
                    }
                } catch let error as DBError where isUnavailable(error) {
                    problems.append((server, error))
                }
            }
        } catch {
            if let spare { await close(spare.session) }
            throw error
        }
        if let spare { return spare }
        throw summary(problems)
    }

    private static func isUnavailable(_ error: DBError) -> Bool {
        switch error {
        case .connection, .timeout: true
        // `cannot_connect_now`: PostgreSQL is starting, stopping or recovering.
        case .server(let error): error.code == "57P03"
        default: false
        }
    }

    private static func summary(_ problems: [(server: ServerAddress, error: DBError)]) -> DBError {
        guard let first = problems.first else { return .connection("The connection has no host.") }
        guard problems.count > 1 else { return first.error }
        let shown = problems.prefix(4).map { "\($0.server): \($0.error.localizedDescription)" }.joined(separator: " ")
        return .connection("None of the servers can be used. \(shown)" + (problems.count > 4 ? " There are \(problems.count - 4) more." : ""))
    }
}

/// `connect_timeout` of libpq: seconds.
public enum ConnectTimeout {
    /// Longer than any server needs to wake up. libpq has no limit with zero, but nobody waits for ever for a window.
    static let longest = Duration.seconds(600)

    /// `nil` when the text is not a number: the default is better than an error.
    public static func parse(_ text: String?) -> Duration? {
        guard let text, let seconds = Int(text.trimmingCharacters(in: .whitespaces)) else { return nil }
        return seconds <= 0 ? longest : min(.seconds(min(seconds, 600)), longest)
    }
}
