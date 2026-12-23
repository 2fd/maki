import DBCore
import DBNet
import Foundation

/// Opens links that are ready to use: connected, authenticated, and with the right database and protocol.
struct RedisConnector: Sendable {
    struct Opened: Sendable {
        let link: RedisLink
        let serverInfo: ServerInfo
        /// A cluster node, which only has database 0.
        let isCluster: Bool
        /// Only asked for when the session is read-only; `nil` when the server does not say.
        let commandFlags: ServerCommandFlags?
    }

    let config: ConnectionConfig
    let endpoint: HostPort
    let tlsServerName: String
    let timeout: Duration
    let isReadOnly: Bool

    func open(database: Int) async throws -> Opened {
        let start = ContinuousClock.now
        let stream = try await ByteStream.connect(to: endpoint, tls: config.tls, tlsServerName: tlsServerName, timeout: timeout)
        let link = RedisLink(stream)
        do {
            return try await withTimeout(max(.zero, timeout - start.duration(to: .now)), "\(endpoint) accepted the connection but did not answer in time.") {
                try await prepare(link, database: database)
            }
        } catch {
            link.close()
            throw error
        }
    }

    // MARK: Handshake

    private func prepare(_ link: RedisLink, database: Int) async throws -> Opened {
        let greeting = try await greet(link)

        var setup = [request("INFO", "server"), request("CLIENT", "SETNAME", AppIdentity.bundleIdentifier)]
        if isReadOnly { setup.append(request("COMMAND", "INFO") + CommandGuard.describedCommands.map { Data($0.lowercased().utf8) }) }
        if database != 0 { setup.append(request("SELECT", database)) }
        try await link.send(setup)
        var replies: [RESPValue] = []
        for _ in setup { replies.append(try await link.receive().value) }

        for case .error(let error) in replies where Self.isLoginNeeded(error) { throw Self.loginNeeded }
        if database != 0, case .error(let error) = replies.last { throw error.serverError() }
        let info = InfoReport(replies.first?.text ?? "")
        let flags = isReadOnly && replies.count > 2 && replies[2].elements != nil ? ServerCommandFlags(replies[2]) : nil
        return Opened(link: link, serverInfo: info.serverInfo ?? greeting.serverInfo,
                      isCluster: (info["redis_mode"] ?? greeting["mode"]) == "cluster", commandFlags: flags)
    }

    private struct Greeting {
        var fields: [String: String] = [:]
        subscript(field: String) -> String? { fields[field] }
        /// For users who may not run INFO.
        var serverInfo: ServerInfo {
            let name = self["server"] ?? "redis"
            return ServerInfo(product: name.lowercased() == "redis" ? "Redis" : name.capitalized, version: self["version"] ?? "")
        }
    }

    /// Asks for RESP3 and logs in. Servers older than Redis 6, and some compatible ones, only know RESP2 and `AUTH`.
    private func greet(_ link: RedisLink) async throws -> Greeting {
        let login = credentials
        let hello = request("HELLO", 3) + (login.map { request("AUTH", $0.username ?? "default", $0.password) } ?? [])
        switch try await firstReply(link, to: hello) {
        case .error(let error):
            switch error.code {
            case "WRONGPASS": throw DBError.authentication(redacted(error))
            case "NOAUTH" where login == nil: throw Self.loginNeeded
            // Sent without being asked, before closing: protected mode and too many clients.
            case "DENIED": throw DBError.connection(redacted(error))
            case _ where error.message.contains("max number of clients"): throw DBError.connection(redacted(error))
            default: break
            }
        case let reply:
            let pairs = (reply.pairs ?? []).compactMap { pair in pair.first.text.map { ($0, pair.second.text ?? "") } }
            return Greeting(fields: Dictionary(pairs) { first, _ in first })
        }
        if let login { try await authenticate(link, login) }
        return Greeting()
    }

    /// The server may hang up right after its message, which makes the write fail but leaves something to read.
    private func firstReply(_ link: RedisLink, to command: [Data]) async throws -> RESPValue {
        do {
            try await link.send([command])
        } catch DBError.connection {}
        return try await link.receive().value
    }

    private func authenticate(_ link: RedisLink, _ login: Credentials) async throws {
        try await link.send([login.username.map { request("AUTH", $0, login.password) } ?? request("AUTH", login.password)])
        guard case .error(var error) = try await link.receive().value else { return }
        // Before Redis 6 there was one password and no users. Connection strings of that time may carry any username.
        if login.username != nil, error.message.lowercased().contains("wrong number of arguments") {
            try await link.send([request("AUTH", login.password)])
            guard case .error(let second) = try await link.receive().value else { return }
            error = second
        }
        throw DBError.authentication(redacted(error))
    }

    // MARK: Credentials

    private struct Credentials {
        var username: String?
        var password: String
    }

    /// `nil` when there is nothing to log in with. A user without a password may exist (`nopass`).
    private var credentials: Credentials? {
        let username = config.username.flatMap { $0.isEmpty ? nil : $0 }
        let password = config.password ?? ""
        if password.isEmpty, username == nil || username == "default" { return nil }
        return Credentials(username: username, password: password)
    }

    private static let loginNeeded = DBError.authentication("The server needs a password.")

    private static func isLoginNeeded(_ error: RedisError) -> Bool {
        error.code == "NOAUTH" || error.message.lowercased().hasSuffix("operation not permitted")
    }

    /// The text of the server, unless it repeats the password (CON-9).
    private func redacted(_ error: RedisError) -> String {
        guard let password = config.password, !password.isEmpty, error.message.contains(password) else { return error.message }
        return "The server rejected the login."
    }
}
