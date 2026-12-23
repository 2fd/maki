import Foundation

/// Turso and the other servers of libSQL (TUR-1).
enum LibSQLAddress {
    private static let tokenNames = ["authtoken", "jwt"]

    /// Whether an `https://…` is one: by its host, or because it brings a token of libSQL.
    static func isAddress(_ body: Scalars) -> Bool {
        let head = body.prefix { !"/?#".unicodeScalars.contains($0) }
        let host = String(head.prefix { $0 != ":" }).lowercased()
        if host.hasSuffix(LibSQLToken.cloudDomain), !["docs", "api", "app", "blog"].contains(String(host.dropLast(LibSQLToken.cloudDomain.count))) { return true }
        guard let question = body.firstIndex(of: "?") else { return false }
        return body[(question + 1)...].split(separator: "&").contains { pair in
            tokenNames.contains(ConnectionParameters.normalized(String(pair.prefix { $0 != "=" })))
        }
    }

    static func parse(_ match: ConnectionStringLocator.URIMatch, in text: PastedText) throws -> ParsedConnection {
        let server = ConnectionStringLocator.server(of: match.bodies[0])
        let variable = text.variables.names.first { name in
            ConnectionStringLocator.servers(in: (text.variables[name] ?? "").scalars).contains { $0.server == server }
        }
        return try parse(match.scheme, body: match.bodies[0], token: .find(for: server, in: variable, of: text))
    }

    // MARK: Variables

    /// The address and the token, which come in two variables. In `DATABASE_URL` only an address of libSQL counts.
    static func readVariables(_ text: PastedText) throws -> ParsedConnection? {
        let variables = text.variables
        let hasOwnToken = variables.has(endingIn: "TURSO_AUTH_TOKEN", "LIBSQL_AUTH_TOKEN")
        guard let name = variables.name(endingIn: LibSQLToken.addressNames) ?? (hasOwnToken ? variables.name(endingIn: ["DATABASE_URL", "DB_URL"]) : nil),
              let address = variables[name] else {
            guard hasOwnToken, ConnectionStringLocator.locateURIs(in: text.lines).first == nil else { return nil }
            return try withoutHost(.only(in: text), "The text has only the token. Type the host of the database.")
        }
        if Placeholder.isWhole(address.scalars) { return try withoutHost(.find(for: "", in: name, of: text), "The host is a placeholder. Type the real one.") }
        guard let match = ConnectionStringLocator.locateURIs(in: [address.scalars], as: .turso).first, [.libSQL, .web].contains(match.scheme.service) else {
            // `TURSO_DATABASE_URL=file:local.db`, for work without a server.
            return SQLiteAddress.locate(in: PastedText(address), as: nil) == nil ? nil : try SQLiteAddress.parse(address.scalars)
        }
        var parsed = try parse(match.scheme, body: match.bodies[0], token: .find(for: ConnectionStringLocator.server(of: match.bodies[0]), in: name, of: text))
        if LibSQLToken.hasSeveral(text) { parsed.notes.append(ConnectionStringParser.severalConnections) }
        return parsed
    }

    private static func withoutHost(_ token: LibSQLToken, _ note: String) throws -> ParsedConnection {
        var draft = ServiceDraft(.libSQL)
        draft.missing = [.host]
        draft.notes.append(note)
        try draft.setToken(token)
        return try draft.finish()
    }

    // MARK: Address

    private static func parse(_ scheme: ConnectionScheme, body: Scalars, token: LibSQLToken) throws -> ParsedConnection {
        let uri: URIBody
        do { uri = try URIBody(body) } catch { throw error.error }
        guard uri.userinfo == nil else { throw DBError.unsupported("A user and password are not supported here. Use the token of the database.") }
        guard uri.hosts.count == 1, let host = uri.hosts.first else { throw HostList.Problem.host.error }
        var draft = ServiceDraft(.libSQL), parameters = ConnectionParameters(query: uri.query)
        try checkPath(uri.path)

        let tokens = parameters.takeAll(tokenNames)
        guard Set(tokens).count < 2 else { throw DBError.syntax(message: "The address has more than one token. Leave only one.", position: nil) }
        draft.usesTLS = try usesTLS(scheme, &parameters, hasPort: host.port != nil)
        let isCloud = host.host.lowercased().hasSuffix(LibSQLToken.cloudDomain), other = token.value
        if tokens.isEmpty, other == nil, isCloud { draft.usesTLS = true }
        // The last chance to say it before the token goes in clear text. The driver refuses it too.
        guard draft.usesTLS || (tokens.isEmpty && other == nil) || isThisMac(host) else {
            throw DBError.unsupported("The token would go over the network without encryption. Use an address that starts with https:// or libsql://.")
        }

        if host.isPlaceholder {
            draft.missing.insert(.host)
            draft.notes.append("The host is a placeholder. Type the real one.")
        } else {
            guard HostList.isIPv6(host.host) || HostList.isValidName(host.host) else { throw HostList.Problem.host.error }
            draft.hosts = [HostPort(host: host.host, port: host.port ?? (draft.usesTLS ? 443 : 80))]
        }
        try draft.setToken(tokens.first.map { LibSQLToken(value: $0) } ?? token)
        if draft.token == nil, draft.missing.isDisjoint(with: [.password]), isCloud {
            draft.missing.insert(.password)
            draft.notes.append("The text has no token. Create one with “turso db tokens create”, and type it.")
        }
        // The key that opens the database goes with each request, as the token does.
        if let key = parameters.take("remoteencryptionkey", "encryptionkey") { draft.options["remote_encryption_key"] = key }
        if !parameters.remaining.isEmpty { draft.notes.append("Only the address and the token are used. The other parameters were ignored.") }
        if let host = draft.hosts.first {
            draft.isLocal = host.isLoopback
            draft.name = host.isLoopback ? "Local libSQL" : host.host.split(separator: ".").first.map(String.init)
            draft.hints = [host.host]
        }
        return try draft.finish()
    }

    /// `libsql` is encrypted unless it says `tls=0`, and then it has no usual port.
    private static func usesTLS(_ scheme: ConnectionScheme, _ parameters: inout ConnectionParameters, hasPort: Bool) throws -> Bool {
        guard let asked = parameters.takeFlag("tls") ?? parameters.takeFlag("secure") else { return scheme.impliesTLS }
        if scheme.service == .web, asked != scheme.impliesTLS {
            throw DBError.syntax(message: "The start of the address and its “tls” parameter say opposite things. Remove one.", position: nil)
        }
        guard asked || hasPort else { throw DBError.syntax(message: "An address without TLS needs a port.", position: nil) }
        return asked
    }

    /// The app adds the path of each request.
    private static func checkPath(_ path: Scalars) throws {
        var parts = path.split(separator: "/").map { String($0) }
        if let last = parts.last, ["pipeline", "cursor"].contains(last) { parts.removeLast() }
        if let last = parts.last, ["v2", "v3"].contains(last) { parts.removeLast() }
        guard parts.isEmpty else { throw DBError.unsupported("An address with a path is not supported. Use only the host and the port.") }
    }

    /// Stricter than `HostPort.isLoopback`: what only Docker knows can be another computer for the DNS of the network.
    private static func isThisMac(_ host: HostToken) -> Bool {
        HostPort(host: host.host, port: 0).isLoopback && !["host.docker.internal", "0.0.0.0"].contains(host.host.lowercased())
    }
}

extension ServiceDraft {
    /// A token that can be of another server is asked for.
    fileprivate mutating func setToken(_ token: LibSQLToken) throws {
        try setToken(token.value)
        guard token.isUnclear else { return }
        missing.insert(.password)
        notes.append("The text has a token, but it does not say that it is for this database, so it was not used. Type the right one.")
    }
}
