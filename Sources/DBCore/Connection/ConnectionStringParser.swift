import Foundation

public struct ParsedConnection: Sendable, Hashable {
    /// Ready to test when nothing is `missing` and `config.parameterProblems` is empty, with a suggested name, alias and environment.
    /// The alias may already be taken: see `ConnectionAlias.unique`.
    public var config: ConnectionConfig
    /// Everything that the user should check, in sentences for the form. It also explains `missing` and the problems with parameters.
    /// Never contains credentials.
    public var notes: [String]
    /// What the text left out, or has as a placeholder (SVC-3). Its field in `config` is empty.
    public var missing: Set<MissingField>
    /// The other databases of the same text, when it is a file that lists several. `config` is the first one.
    public var alternatives: [ConnectionConfig]
    public init(config: ConnectionConfig, notes: [String] = [], missing: Set<MissingField> = [], alternatives: [ConnectionConfig] = []) {
        self.config = config
        self.notes = notes
        self.missing = missing
        self.alternatives = alternatives
    }
}

/// What the form has to ask for.
public enum MissingField: String, Sendable, Hashable, CaseIterable {
    case file, host, accountID, databaseID, project, username
    /// Or the token of a service.
    case password
    case database
    /// How to log in to Google: a key file or the login of `gcloud`.
    case googleCredentials
    /// The file is named by a path that means nothing outside of the folder of the project.
    case caCertificate
    /// The files that the text names have to be chosen by the user: see `ConnectionConfig.clientCertificateFiles`.
    case clientCertificate
}

/// Reads whatever people paste as a connection (CON-1…CON-4, SVC-2, SVC-3): URIs, JDBC, libpq settings, the commands that the panels of
/// the services give, blocks of variables, `wrangler` files, keys of Google, paths of SQLite files, or a bare `host:port` with a
/// well-known port; with quotes, `export X=…` or other text around.
///
/// It only reads text. It never opens the files that the text names, and no command, program or server for Google or Cloudflare
/// that comes in it gets into the connection.
public enum ConnectionStringParser {
    static let maximumLength = 64 * 1024

    /// Throws `DBError.syntax` or `.unsupported`, with a message for the user that never repeats the pasted text.
    /// - Parameter kind: what the user chose, for text that does not tell by itself: the `https://…` of a server of libSQL that is not
    ///   Turso, or the path of a file with an unusual name.
    public static func parse(_ text: String, as kind: ServiceKind? = nil) throws -> ParsedConnection {
        guard text.utf8.count <= maximumLength else {
            throw DBError.syntax(message: "The text is too long to be a connection string.", position: nil)
        }
        let pasted = PastedText(text)
        for read in [GoogleKeyFile.read, WranglerFile.read, ToolCommand.read, LibSQLAddress.readVariables, D1Address.readVariables,
                     BigQueryAddress.readVariables, BigQueryAddress.readSettings] {
            if let parsed = try read(pasted) { return parsed }
        }
        let located = ConnectionStringLocator.locateURIs(in: pasted.lines, as: kind)
        let file = SQLiteAddress.locate(in: pasted, as: kind)
        if let file, file.line <= located.line {
            var parsed = try SQLiteAddress.parse(file.text)
            // Both find the same address when it is alone.
            if located.hasMore || located.first.map({ $0.scheme.service != .file || located.line != file.line }) ?? false { parsed.notes.append(severalConnections) }
            return parsed
        }
        if let match = located.first {
            var parsed = try parse(match, in: pasted)
            if located.hasMore || file != nil { parsed.notes.append(severalConnections) }
            return parsed
        }
        if let parsed = try parseSettings(ConnectionStringLocator.unwrap(text.scalars)) ?? ServerVariables.read(pasted) { return parsed }
        for line in pasted.lines {
            if let parsed = try parseSettings(ConnectionStringLocator.unwrap(line)) { return parsed }
        }
        if let parsed = try parseBareText(ConnectionStringLocator.unwrap(text.scalars)) { return parsed }
        if let scheme = located.unsupportedScheme { throw DBError.syntax(message: explanation(ofScheme: scheme), position: nil) }
        throw DBError.syntax(message: "This is not a connection string. Paste something like postgres://user:password@host:5432/database.",
                             position: nil)
    }

    /// The connection to a SQLite file that the user chose or dropped, whatever its name (LITE-1). It is not opened.
    public static func parse(sqliteFile path: String) throws -> ParsedConnection { try SQLiteAddress.connection(to: path) }

    /// True when `parse` succeeds. Fast enough to call on every paste.
    public static func canParse(_ text: String) -> Bool { (try? parse(text)) != nil }

    static let severalConnections = "The text has more than one connection string. The first one is used."

    /// The ones of web pages and of files are known, but these addresses do not say what they are.
    private static func explanation(ofScheme name: String) -> String {
        switch ConnectionScheme(name)?.service {
        case .web: "This web address does not say which service it is. If it is a libSQL or Turso server, choose Turso and paste it again."
        case .file: "This address does not say which file it is. Paste only the path of the SQLite file, or choose the file."
        default: "“\(name)” is not supported. Use PostgreSQL, MySQL, SQLite, Cloudflare D1, Turso, BigQuery, Redis, Memcached or MongoDB."
        }
    }

    // MARK: Formats

    private static func parse(_ match: ConnectionStringLocator.URIMatch, in text: PastedText) throws -> ParsedConnection {
        switch match.scheme.service {
        case .file: try SQLiteAddress.parse(match.whole)
        case .libSQL: try LibSQLAddress.parse(match, in: text)
        case .d1: try D1Address.parse(match)
        case .bigQuery: try BigQueryAddress.parse(match)
        case .web: try D1Address.isAddress(match.bodies[0]) ? D1Address.parsePage(match, in: text) : LibSQLAddress.parse(match, in: text)
        case nil: try parseServer(match) { try ServerVariables.completeTLS(of: &$0, at: match.whole, in: text) }
        }
    }

    /// - Parameter complete: adds what is next to the URI, such as the options of a command.
    static func parseServer(_ match: ConnectionStringLocator.URIMatch,
                            complete: (inout ConnectionDraft) throws -> Void = { _ in }) throws -> ParsedConnection {
        var firstError: (any Error)?
        for body in match.bodies {
            do {
                var draft = try draft(match.scheme, body: body)
                try complete(&draft)
                return try draft.finish()
            } catch {
                firstError = firstError ?? error
            }
        }
        throw firstError ?? HostList.Problem.host.error
    }

    private static func draft(_ scheme: ConnectionScheme, body: Scalars) throws -> ConnectionDraft {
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
        draft.readDatabase(path: uri.path)
        draft.parameters = ConnectionParameters(query: uri.query)
        return draft
    }

    private static func parseSettings(_ text: Scalars) throws -> ParsedConnection? {
        guard let pairs = try LibpqConninfo.parse(text) else { return nil }
        var draft = ConnectionDraft(engine: .postgres)
        draft.parameters = ConnectionParameters(pairs)
        return try draft.finish()
    }

    // MARK: Without any format

    private static func parseBareText(_ text: Scalars) throws -> ParsedConnection? {
        guard !text.contains(where: \.isBlank) else { return nil }
        if let parsed = try AmazonToken(text)?.connection() ?? D1Address.parseToken(text) { return parsed }
        if CloudSQLInstance(String(text)) != nil {
            var draft = ConnectionDraft(engine: .postgres)
            draft.hosts = [HostToken(host: String(text))]
            draft.notes.append("The name does not tell the engine. It is set to PostgreSQL.")
            return try draft.finish()
        }
        guard let hosts = try? HostList.parse(text), let first = hosts.first, !first.host.isEmpty,
              let port = first.port, let engine = Engine.allCases.first(where: { $0.defaultPort == port }) else { return nil }
        var draft = ConnectionDraft(engine: engine)
        draft.hosts = hosts
        return try draft.finish()
    }
}
