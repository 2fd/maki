import Foundation

public struct ParsedConnection: Sendable, Hashable {
    /// Complete and ready to test, with a suggested name, alias and environment. The alias may already be taken:
    /// see `ConnectionAlias.unique`.
    public var config: ConnectionConfig
    /// What the user should check, in sentences for the form. Never contains credentials.
    public var notes: [String]
    public init(config: ConnectionConfig, notes: [String] = []) { self.config = config; self.notes = notes }
}

/// Reads whatever people paste as a connection string (CON-1…CON-4): URIs, JDBC, libpq settings or a bare
/// `host:port` with a well-known port, with quotes, `export X=…` or a shell command around.
public enum ConnectionStringParser {
    static let maximumLength = 64 * 1024

    /// Throws `DBError.syntax` with a message for the user that never repeats the pasted text.
    public static func parse(_ text: String) throws -> ParsedConnection {
        guard text.utf8.count <= maximumLength else {
            throw DBError.syntax(message: "The text is too long to be a connection string.", position: nil)
        }
        let located = ConnectionStringLocator.locateURIs(in: text)
        if let match = located.first {
            var parsed = try parseURI(match)
            if located.hasMore { parsed.notes.append("The text has more than one connection string. The first one is used.") }
            return parsed
        }
        for candidate in [text.scalars] + ConnectionStringLocator.lines(of: text) {
            if let parsed = try parseSettings(ConnectionStringLocator.unwrap(candidate)) { return parsed }
        }
        if let parsed = try parseBareAddress(ConnectionStringLocator.unwrap(text.scalars)) { return parsed }
        if let scheme = located.unsupportedScheme {
            throw DBError.syntax(message: "“\(scheme)” is not supported. Use PostgreSQL, MySQL, Redis, Memcached or MongoDB.", position: nil)
        }
        throw DBError.syntax(message: "This is not a connection string. Paste something like postgres://user:password@host:5432/database.",
                             position: nil)
    }

    /// True when `parse` succeeds. Fast enough to call on every paste.
    public static func canParse(_ text: String) -> Bool { (try? parse(text)) != nil }

    // MARK: Formats

    private static func parseURI(_ match: ConnectionStringLocator.URIMatch) throws -> ParsedConnection {
        var firstError: (any Error)?
        for body in match.bodies {
            do { return try parseURI(match.scheme, body: body) } catch { firstError = firstError ?? error }
        }
        throw firstError ?? HostList.Problem.host.error
    }

    private static func parseURI(_ scheme: ConnectionScheme, body: Scalars) throws -> ParsedConnection {
        let uri: URIBody
        do { uri = try URIBody(body) } catch { throw error.error }
        var draft = ConnectionDraft(engine: scheme.engine, scheme: scheme)
        draft.hosts = uri.hosts
        if let userinfo = uri.userinfo { draft.readUserinfo(userinfo) }
        if uri.isAmbiguous {
            draft.notes.append("The password has unescaped special characters, so the host can be read in more than one way. Check the user, password and host.")
        }
        if uri.hasFragment {
            draft.notes.append("Everything after “#” was ignored. If it belongs to a value, write “#” as %23.")
        }
        var path = uri.path
        while path.last == "/" { path.removeLast() }
        draft.database = PercentEncoding.decode(path).text
        draft.parameters = ConnectionParameters(query: uri.query)
        return try draft.finish()
    }

    private static func parseSettings(_ text: Scalars) throws -> ParsedConnection? {
        guard let pairs = try LibpqConninfo.parse(text) else { return nil }
        var draft = ConnectionDraft(engine: .postgres)
        draft.parameters = ConnectionParameters(pairs)
        return try draft.finish()
    }

    private static func parseBareAddress(_ text: Scalars) throws -> ParsedConnection? {
        guard !text.contains(where: \.isBlank), let hosts = try? HostList.parse(text), let first = hosts.first, !first.host.isEmpty,
              let port = first.port, let engine = Engine.allCases.first(where: { $0.defaultPort == port }) else { return nil }
        var draft = ConnectionDraft(engine: engine)
        draft.hosts = hosts
        return try draft.finish()
    }
}
