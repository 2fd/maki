import DBCore
import Foundation

/// The part of the form that says how to reach the server, as the user types it. Two equal values connect in the same way.
struct ServerFields: Hashable {
    struct Parameter: Hashable, Identifiable {
        let id: UUID
        var key: String
        var value: String

        init(id: UUID = UUID(), key: String = "", value: String = "") {
            self.id = id
            self.key = key
            self.value = value
        }
    }

    var engine = Engine.postgres
    /// For MongoDB, one or more `host:port` separated by commas.
    var host = ""
    /// Empty for the usual port of the engine.
    var port = ""
    var usesSRV = false
    var username = ""
    var password = ""
    var database = ""
    var tlsMode = TLSMode.prefer
    var caCertificatePath = ""
    var usesSSH = false
    var sshHost = ""
    var sshPort = ""
    var sshUsername = ""
    var sshIdentityFile = ""
    var parameters: [Parameter] = []

    init() {}

    init(_ config: ConnectionConfig) {
        engine = config.engine
        usesSRV = config.usesSRV
        if config.engine == .mongodb, !config.usesSRV {
            host = config.hosts.map(\.description).joined(separator: ", ")
        } else {
            host = config.primaryHost.host
            port = config.primaryHost.port == config.engine.defaultPort ? "" : String(config.primaryHost.port)
        }
        username = config.username ?? ""
        password = config.password ?? ""
        database = config.database ?? ""
        tlsMode = config.tls.mode
        caCertificatePath = config.tls.caCertificatePath ?? ""
        if let ssh = config.ssh {
            usesSSH = true
            sshHost = ssh.host
            sshPort = ssh.port.map(String.init) ?? ""
            sshUsername = ssh.username ?? ""
            sshIdentityFile = ssh.identityFile ?? ""
        }
        parameters = config.options.sorted { $0.key < $1.key }.map { Parameter(key: $0.key, value: $0.value) }
    }

    // MARK: What each engine has

    var hasCredentials: Bool { engine != .memcached }
    var hasDatabase: Bool { engine != .memcached }
    var hasPort: Bool { engine != .mongodb }
    /// Only the last two modes read the certificate, but one that came in a connection string is never hidden.
    var hasCACertificate: Bool { tlsMode == .verifyCA || tlsMode == .verifyFull || (tlsMode != .disable && !caCertificatePath.isEmpty) }

    /// Keeps what the new engine also has, and moves the defaults of the old one to those of the new one.
    mutating func change(to engine: Engine) {
        guard engine != self.engine else { return }
        if tlsMode == Self.defaultTLSMode(for: self.engine) { tlsMode = Self.defaultTLSMode(for: engine) }
        if port == String(engine.defaultPort) { port = "" }
        if self.engine == .mongodb, let first = Self.addresses(in: host)?.first {
            host = first.host
            port = [self.engine.defaultPort, engine.defaultPort].contains(first.port) ? "" : String(first.port)
        } else if engine == .mongodb, let port = Self.port(self.port), !host.isEmpty {
            host = HostPort(host: host, port: port).description
            self.port = ""
        }
        usesSRV = false
        // Parameters mean something to one engine only, and drivers may refuse the ones they do not know.
        parameters = []
        self.engine = engine
    }

    /// Splits `host:port` that was pasted in the host field.
    mutating func separatePort() {
        let parts = trimmed(host).split(separator: ":", omittingEmptySubsequences: false)
        guard hasPort, parts.count == 2, Self.port(String(parts[1])) != nil else { return }
        host = String(parts[0])
        port = parts[1] == "\(engine.defaultPort)" ? "" : String(parts[1])
    }

    static func defaultTLSMode(for engine: Engine) -> TLSMode { engine.isSQL ? .prefer : .disable }

    // MARK: Reading

    /// `nil` when something in the address is not valid.
    var hosts: [HostPort]? {
        let text = trimmed(host)
        if engine == .mongodb, !usesSRV { return Self.addresses(in: text) }
        let isBareIPv6 = text.contains(":") && !text.hasSuffix("]")
        guard let port = hasPort && !trimmed(port).isEmpty ? Self.port(port) : engine.defaultPort,
              let addresses = Self.addresses(in: isBareIPv6 ? "[\(text)]" : text), addresses.count == 1 else { return nil }
        return [HostPort(host: addresses[0].host, port: port)]
    }

    /// The parser of connection strings owns the rules for host names.
    private static func addresses(in text: String) -> [HostPort]? {
        let names = text.split(separator: ",", omittingEmptySubsequences: false).map { trimmed(String($0)) }
        let text = names.joined(separator: ",")
        // Characters that would end the host part of a URI, or that the parser takes for quotes or separators and removes.
        guard (1...4096).contains(text.utf8.count), !text.contains(where: { "/?#@\\\"'`“”‘’«»<>;()&".contains($0) || $0.isWhitespace }),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              !names.contains(where: { $0.isEmpty || $0.hasPrefix(":") }) else { return nil }
        return (try? ConnectionStringParser.parse("mongodb://\(text.replacing("%", with: "%25"))"))?.config.hosts
    }

    private static func port(_ text: String) -> Int? {
        let text = trimmed(text)
        guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(text), (1...65535).contains(port) else { return nil }
        return port
    }

    var problems: [FormField: String] {
        var problems: [FormField: String] = [:]
        if hasPort, !trimmed(port).isEmpty, Self.port(port) == nil { problems[.port] = "The port must be a number from 1 to 65535." }
        if trimmed(host).isEmpty {
            problems[.host] = "Type a host."
        } else if hosts == nil, problems[.port] == nil {
            problems[.host] = engine == .mongodb && !usesSRV
                ? "Use names or IP addresses with an optional port, separated by commas."
                : "Use a name or an IP address, without the port."
        }
        if hasDatabase, engine == .redis, !trimmed(database).isEmpty, Int(trimmed(database)).map({ $0 < 0 }) ?? true {
            problems[.database] = "Redis databases are numbers, starting at 0."
        }
        if usesSSH {
            if let problem = Self.problemOfSSHName(sshHost) { problems[.sshHost] = trimmed(sshHost).isEmpty ? "Type the SSH host." : problem }
            if !trimmed(sshUsername).isEmpty, let problem = Self.problemOfSSHName(sshUsername) { problems[.sshUsername] = problem }
            if !trimmed(sshPort).isEmpty, Self.port(sshPort) == nil { problems[.sshPort] = "The port must be a number from 1 to 65535." }
            if trimmed(sshIdentityFile).hasPrefix("-") { problems[.sshIdentityFile] = "Type the path of a private key." }
        }
        if parameters.contains(where: { trimmed($0.key).isEmpty && !$0.value.isEmpty }) {
            problems[.parameters] = "Type a name for each parameter, or remove it."
        } else if hasRepeatedParameters {
            problems[.parameters] = "Two parameters have the same name. Remove one."
        }
        for (field, text) in [(FormField.username, username), (.password, password), (.database, database), (.caCertificate, caCertificatePath)]
        where text.unicodeScalars.contains("\0") {
            problems[field] = "This has a zero byte, which servers do not accept. Type it again."
        }
        return problems
    }

    private var hasRepeatedParameters: Bool {
        let names = parameters.map { trimmed($0.key) }.filter { !$0.isEmpty }
        return Set(names).count < names.count
    }

    /// `ssh` would read a leading dash as an option.
    private static func problemOfSSHName(_ text: String) -> String? {
        let text = trimmed(text)
        let isValid = !text.isEmpty && !text.hasPrefix("-")
            && text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || ".-_:@%+[]".unicodeScalars.contains($0) }
        return isValid ? nil : "Use only letters, digits, dots and dashes."
    }

    /// Fills the parts of a connection that this value describes. `nil` when there are problems.
    func apply(to config: ConnectionConfig) -> ConnectionConfig? {
        guard problems.isEmpty, let hosts else { return nil }
        var config = config
        config.engine = engine
        config.hosts = hosts
        config.usesSRV = usesSRV && engine == .mongodb
        config.username = hasCredentials ? nonEmpty(username) : nil
        config.password = hasCredentials ? nonEmpty(password) : nil
        config.database = hasDatabase ? nonEmpty(engine == .redis ? trimmed(database) : database) : nil
        config.tls = TLSConfig(mode: tlsMode, caCertificatePath: !hasCACertificate ? nil : nonEmpty(trimmed(caCertificatePath)))
        config.ssh = usesSSH ? SSHConfig(host: trimmed(sshHost), port: Self.port(sshPort), username: nonEmpty(trimmed(sshUsername)),
                                         identityFile: nonEmpty(trimmed(sshIdentityFile))) : nil
        config.options = Dictionary(parameters.map { (trimmed($0.key), $0.value) }.filter { !$0.0.isEmpty }, uniquingKeysWith: { _, last in last })
        return config
    }
}

func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }

// The default description would print the password (CON-9).
extension ServerFields: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "\(engine.displayName) at \(host)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

extension ServerFields.Parameter {
    /// Asks the formatter, which leaves secrets out unless told otherwise.
    var isSecret: Bool {
        let config = ConnectionConfig(name: "", engine: .postgres, hosts: [HostPort(host: "localhost", port: 5432)], options: [key: value.isEmpty ? "-" : value])
        return ConnectionStringFormatter.string(from: config, includePassword: true) != ConnectionStringFormatter.string(from: config, includePassword: false)
    }
}

extension ServerFields.Parameter: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { key }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["key": key]) }
}
