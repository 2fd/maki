import Foundation

/// Pieces of a connection to a service on their way to a `ConnectionConfig`. It is `ConnectionDraft` for what is not a server of an engine.
struct ServiceDraft {
    var service: ConnectionService
    var hosts: [HostPort] = []
    var token: String?
    var usesTLS = true
    var options: [String: String] = [:]
    var authentication: Authentication?
    var limits: QueryLimits?
    var notes: [String] = []
    var missing: Set<MissingField> = []
    /// What to call it, and the names that can tell its environment.
    var name: String?
    var hints: [String] = []
    var isLocal = false

    init(_ service: ConnectionService) { self.service = service }

    mutating func finish(alternatives: [ConnectionConfig] = []) throws -> ParsedConnection {
        let kind = ConnectionConfig(name: "", engine: service.engine, hosts: [HostPort(host: "", port: 0)], service: service).serviceKind
        let (environment, note) = ConnectionSuggestions.environment(isLocal: isLocal, hints: hints + [name ?? ""])
        // Nothing to look at yet.
        if let note, name != nil || !hints.isEmpty { notes.append(note) }
        let title = ConnectionSuggestions.name(base: name, fallback: kind.displayName, environment: environment)
        let tls = TLSConfig(mode: usesTLS && service.hasHost ? .verifyFull : .disable)
        var config = ConnectionConfig(name: title, engine: service.engine, hosts: [HostPort(host: "", port: 0)], password: token, tls: tls, options: options,
                                      environment: environment, alias: ConnectionAlias.slugify(title), service: service, authentication: authentication, limits: limits)
        config.hosts = hosts
        guard !([config.placeDetail, token ?? ""] + options.keys + options.values).contains(where: { $0.containsScalar("\0") }) else {
            throw DBError.syntax(message: "A value contains a zero byte (%00), which is not valid there.", position: nil)
        }
        return ParsedConnection(config: config, notes: notes, missing: missing, alternatives: alternatives)
    }

    /// A token goes in a header, so it cannot have anything that would end it. Placeholders are reported instead.
    mutating func setToken(_ text: String?) throws {
        guard let text, !text.isEmpty else { return }
        guard !Placeholder.isWhole(text.scalars) else {
            missing.insert(.password)
            notes.append("The token is a placeholder. Type the real one.")
            return
        }
        guard text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw DBError.syntax(message: "The token has characters that a token cannot have. Copy it again.", position: nil)
        }
        token = text
        missing.remove(.password)
    }
}
