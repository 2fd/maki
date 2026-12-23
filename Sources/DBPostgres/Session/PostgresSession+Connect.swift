import DBCore
import DBNet
import Foundation

/// A connection that logged in and that the session may use.
struct Candidate {
    let connection: PostgresConnection
    let identity: ServerIdentity
    let database: String?
    let fit: ServerSearch.Fit
}

extension PostgresSession {
    private static let probeLimit = Duration.seconds(5)

    // MARK: Opening

    /// Replaces the current connection, once the new one works.
    /// - Parameter current: The server to try first.
    func open(database name: String?, preferring current: ServerAddress? = nil) async throws {
        let servers = (current.map { [$0] } ?? []) + target.servers.filter { $0 != current }
        let winner: Candidate
        do {
            let found = try await ServerSearch.connect(to: servers) { @Sendable server in
                try await self.addCandidate(server, database: name)
            } check: { @Sendable id in
                await self.fit(ofCandidate: id)
            } close: { @Sendable id in
                await self.dismissCandidate(id)
            }
            guard let candidate = candidates.removeValue(forKey: found.session) else { throw DBError.connection("The connection is closed.") }
            winner = candidate
        } catch {
            try throwIfInterrupted()
            throw error
        }
        guard !isClosed else {
            winner.connection.close()
            throw DBError.connection("The connection is closed.")
        }
        let previous = connection
        (connection, server, database) = (winner.connection, winner.identity, winner.database ?? name ?? target.user)
        // OIDs of other databases mean other types.
        types = TypeCatalog()
        await previous?.terminate()
    }

    private func addCandidate(_ server: ServerAddress, database: String?) async throws -> Int {
        let candidate = try await dial(server, database: database)
        let id = nextID()
        candidates[id] = candidate
        return id
    }

    private func fit(ofCandidate id: Int) -> ServerSearch.Fit { candidates[id]?.fit ?? .wrong("The connection is closed.") }
    private func dismissCandidate(_ id: Int) async { await candidates.removeValue(forKey: id)?.connection.terminate() }

    /// Connects to one server, logs in and finds out what it is.
    func dial(_ server: ServerAddress, database name: String?) async throws -> Candidate {
        guard !isClosed else { throw DBError.connection("The connection is closed.") }
        let (route, password) = try await work { [target] in (try await target.route(to: server), try await target.password(for: server)) }
        let started = ContinuousClock.now
        let stream = try await openStream(route)
        let limit = Watchdog(target.connectTimeout - (.now - started), closing: stream)
        let connection = PostgresConnection(stream: stream, route: route)
        do {
            try throwIfInterrupted()
            activity = .loggingIn(stream)
            defer { activity = nil }
            try await connection.logIn(to: target, password: password, database: name)
            let (identity, current) = try await identify(connection)
            if purpose.isReadOnly { try await prepareReadOnly(connection) }
            let candidate = Candidate(connection: connection, identity: identity, database: current, fit: try await fit(of: connection))
            guard !limit.hasFired, !isClosed else { throw DBError.connection("The connection is closed.") }
            return candidate
        } catch {
            connection.close()
            try throwIfInterrupted()
            guard !limit.hasFired else {
                throw advised(.timeout("\(route.endpoint) accepted the connection but did not complete the login in time."), route)
            }
            if case DBError.authentication(let message) = error, let authentication = target.config.authentication, let password {
                // It may have ended before its time, and the next login needs another one.
                target.logins.forget(password)
                throw DBError.authentication([message.asSentence, authentication.advice].compactMap(\.self).joined(separator: " "))
            }
            throw error
        }
    }

    private func openStream(_ route: ServerRoute) async throws -> ByteStream {
        try throwIfInterrupted()
        let connecting = Task { [tls = target.config.tls, limit = target.connectTimeout] in try await route.openStream(tls: tls, timeout: limit) }
        activity = .connecting(connecting)
        defer { activity = nil }
        do {
            return try await connecting.value
        } catch {
            try throwIfInterrupted()
            if let error = error as? DBError { throw advised(error, route) }
            throw error
        }
    }

    private func advised(_ error: DBError, _ route: ServerRoute) -> DBError {
        guard case .timeout(let message) = error, let advice = route.service.timeoutAdvice else { return error }
        return .timeout("\(message.asSentence) \(advice)")
    }

    private func identify(_ connection: PostgresConnection) async throws -> (ServerIdentity, database: String?) {
        let query = try FrontendMessage.query("SELECT pg_catalog.version(), current_database()")
        let response = try await exchange(Request(query, interruptibility: .disconnect), on: connection)
        // The console of PgBouncer does not run it, but is still useful.
        let row = CatalogRow(values: response.results.first?.rows.first ?? [])
        return (ServerIdentity(banner: row.text(0) ?? "", reported: connection.serverVersion), row.text(1))
    }

    /// Servers say it by themselves since PostgreSQL 14. The others are asked, as libpq does.
    private func fit(of connection: PostgresConnection) async throws -> ServerSearch.Fit {
        let kind = target.parameters.serverKind
        guard let trait = kind.trait else { return .good }
        let isStandby = connection.parameters["in_hot_standby"].map { $0 == "on" }
        switch trait {
        case .standby:
            if let isStandby { return kind.fit(hasTrait: isStandby) }
            return kind.fit(hasTrait: try await ask("SELECT pg_catalog.pg_is_in_recovery()", on: connection))
        case .readOnly:
            if let isStandby, let value = connection.parameters["default_transaction_read_only"] { return kind.fit(hasTrait: isStandby || value == "on") }
            return kind.fit(hasTrait: try await ask("SHOW transaction_read_only", on: connection))
        }
    }

    private func ask(_ query: String, on connection: PostgresConnection) async throws -> Bool {
        switch try await run(query, on: connection, interruptibility: .disconnect).first?.rows.first?.first {
        case .bool(let answer)?: return answer
        case .text("on")?: return true
        case .text("off")?: return false
        default: throw DBError.unsupported("The server does not say which kind it is, and the connection asks for one kind (target_session_attrs).")
        }
    }

    // MARK: Keeping it open

    /// Makes sure that there is a connection to send a statement to. Only interactive sessions reconnect (ENG-4).
    func ready() async throws -> PostgresConnection {
        if let connection, connection.isOpen {
            if .now - connection.lastUsed < idleLimit { return try await speakingUTF8(connection) }
            if await answers(connection) { return try await speakingUTF8(connection) }
            try throwIfInterrupted()
        }
        let hadTransaction = connection.map { $0.transaction != .idle } ?? false
        connection = nil
        if hadTransaction {
            throw DBError.connection("The connection dropped and the server rolled back the open transaction. Start it again.")
        }
        guard case .interactive = purpose else { throw DBError.connection("The connection to the server dropped.") }
        try await open(database: database)
        pendingNotices.append("The connection had dropped and was opened again. Session settings and temporary tables were lost.")
        guard let connection else { throw DBError.connection("The connection is closed.") }
        return connection
    }

    private func answers(_ connection: PostgresConnection) async -> Bool {
        let limit = Watchdog(Self.probeLimit, closing: connection.stream)
        defer { withExtendedLifetime(limit) {} }
        let probe = Request(FrontendMessage.sync, interruptibility: .disconnect, expectsResult: false)
        return (try? await exchange(probe, on: connection)) != nil && connection.isOpen
    }

    /// Undoes a change of `client_encoding` by the user, because every text goes out as UTF-8.
    func speakingUTF8(_ connection: PostgresConnection) async throws -> PostgresConnection {
        if !connection.speaksUTF8, connection.transaction != .failed {
            _ = try await exchange(Request(try FrontendMessage.query("SET client_encoding TO 'UTF8'")), on: connection)
        }
        return connection
    }

    // MARK: Read-only

    /// `prepareReadOnly` makes sure of it before the session is handed over, and each statement does it again.
    public var readOnlyGuarantee: ReadOnlyGuarantee {
        guard purpose.isReadOnly, connection != nil else { return .unchecked }
        guard server.family != .redshift else {
            return .app(reason: "This app blocks changes. Redshift says that its transactions are read-only, and nobody checked that it stops every change.")
        }
        return .server(reason: "\(server.info.product) runs each statement in a read-only transaction, and confirms it every time.")
    }

    // MARK: Poolers

    /// Whether each transaction can get another session of the server (PG-5). `nil` also when there is no way to know.
    func findPooler(on connection: PostgresConnection) async throws -> TransactionPooler? {
        if let pooler = connection.pooler { return pooler }
        // PgBouncer already said that it is in session mode, and RDS Proxy keeps the session of a client that changes a setting, as dumps do.
        guard connection.parameters["pgbouncer.pool_mode"] == nil, !connection.route.service.isRDSProxy, server.family == .postgres else { return nil }
        // Poolers give a key of their own instead of the one of the server, and so do other proxies.
        guard let session = try await serverSession(of: connection), session != connection.backendKey.map({ Int($0.processID) }) else { return nil }
        // Two clients that are connected at the same time and get the same session: it belongs to neither.
        guard let other = try? await dial(connection.route.server, database: database).connection else { return nil }
        defer { other.close() }
        _ = try await run("BEGIN", on: other)
        let isShared = if try await serverSession(of: other) == session { true } else { try await serverSession(of: connection) != session }
        await other.terminate()
        return isShared ? .unnamed : nil
    }

    private func serverSession(of connection: PostgresConnection) async throws -> Int? {
        CatalogRow(values: try await run("SELECT pg_catalog.pg_backend_pid()", on: connection).first?.rows.first ?? []).integer(0)
    }
}
