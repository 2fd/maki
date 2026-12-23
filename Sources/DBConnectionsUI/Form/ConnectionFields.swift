import DBCore
import Foundation

/// Everything that can have a problem or take the focus, in the order of the form.
enum FormField: Hashable, CaseIterable {
    case connectionString
    case name, host, port, username, password, database, group
    case caCertificate, sshHost, sshPort, sshUsername, sshIdentityFile, parameters
    case alias
}

/// The form as the user types it. What is left empty gets a value guessed from the rest.
struct ConnectionFields: Hashable {
    var name = ""
    var server = ServerFields()
    /// `nil` until the user picks one: it follows the host, so that a production server is not taken for a local one.
    var environment: ConnectionEnvironment?
    var color = ConnectionColor.gray
    var group = ""
    var alias = ""
    var agentAccess = AgentAccess.readOnly
    var safeMode = SafeMode.off

    init() {}

    init(_ config: ConnectionConfig) {
        name = config.name
        server = ServerFields(config)
        environment = config.environment
        color = config.color
        group = config.group ?? ""
        alias = config.alias
        agentAccess = config.agentAccess
        safeMode = config.safeMode
    }

    /// Name and environment that the host and the database suggest.
    var suggestion: (name: String, environment: ConnectionEnvironment)? {
        guard let hosts = server.hosts else { return nil }
        let address = ConnectionConfig(name: "", engine: server.engine, hosts: hosts, usesSRV: server.usesSRV,
                                       database: server.hasDatabase ? String(server.database.prefix(200)) : nil)
        let text = ConnectionStringFormatter.string(from: address, includePassword: false)
        return (try? ConnectionStringParser.parse(text)).map { ($0.config.name, $0.config.environment) }
    }

    var effectiveName: String { nonEmpty(trimmed(name)) ?? suggestion?.name ?? server.engine.displayName }
    var effectiveEnvironment: ConnectionEnvironment { environment ?? suggestion?.environment ?? .development }

    /// The alias that will be saved. `aliases` are those of the other connections.
    func effectiveAlias(among aliases: [String]) -> String {
        nonEmpty(trimmed(alias)) ?? ConnectionAlias.unique(ConnectionAlias.slugify(effectiveName), among: aliases)
    }

    func problems(among aliases: [String]) -> [FormField: String] {
        var problems = server.problems
        problems[.alias] = ConnectionAlias.problem(with: effectiveAlias(among: aliases), among: aliases)
        return problems
    }

    /// `nil` when there are problems.
    func config(id: UUID, among aliases: [String]) -> ConnectionConfig? {
        guard problems(among: aliases).isEmpty else { return nil }
        let settings = ConnectionConfig(id: id, name: effectiveName, engine: server.engine, hosts: [HostPort(host: "", port: 0)],
                                        environment: effectiveEnvironment, color: color, group: nonEmpty(trimmed(group)),
                                        alias: effectiveAlias(among: aliases), agentAccess: agentAccess, safeMode: safeMode)
        return server.apply(to: settings)
    }
}
