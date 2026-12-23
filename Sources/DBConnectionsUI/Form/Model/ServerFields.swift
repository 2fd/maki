import DBCore
import Foundation

/// The part of the form that says how to reach the database and who logs in, as the user types it. Two equal values connect in the same way.
///
/// It has the fields of every service, so that a look at another one loses nothing. Only the ones of `kind` are read.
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

    /// Like `BigQueryProject`, with empty text for what it leaves out.
    struct Project: Hashable {
        var project = "", dataset = "", location = "", billingProject = ""
    }

    /// `change(to:)` also moves the defaults.
    var kind = ServiceKind.postgres
    /// A name or an address. Also the path of a socket for PostgreSQL and MySQL, and several separated by commas for MongoDB and PostgreSQL.
    var host = ""
    /// Empty for the usual port.
    var port = ""
    var usesSRV = false
    var login = LoginFields()
    var database = ""
    var file = SQLiteFile(path: "")
    var d1 = D1Database(accountID: "", databaseID: "")
    var bigQuery = Project()

    var tlsMode = TLSMode.prefer
    var caCertificatePath = ""
    var certificate = CertificateFields()
    /// Of libSQL: what a server needs to open a database that is encrypted on its disk.
    var usesEncryptionKey = false
    var encryptionKey = ""
    var usesSSH = false
    var sshHost = ""
    var sshPort = ""
    var sshUsername = ""
    var sshIdentityFile = ""
    var parameters: [Parameter] = []

    private static let encryptionKeyName = "remote_encryption_key"

    init() {}

    init(_ config: ConnectionConfig) {
        kind = config.serviceKind
        tlsMode = config.tls.mode
        caCertificatePath = config.tls.caCertificatePath ?? ""
        certificate = CertificateFields(config.tls.clientIdentity)
        login = LoginFields(username: config.username, password: config.password, authentication: config.authentication, for: kind)
        database = config.database ?? ""
        switch config.endpoint {
        case .servers(let hosts, let usesSRV):
            self.usesSRV = usesSRV
            readHosts(hosts)
        case .libSQL(let host): readHosts([host])
        case .file(let file): self.file = file
        case .d1(let database): d1 = database
        case .bigQuery(let place):
            bigQuery = Project(project: place.project, dataset: place.dataset ?? "", location: place.location ?? "", billingProject: place.billingProject ?? "")
        }
        if let ssh = config.ssh {
            usesSSH = true
            sshHost = ssh.host
            sshPort = ssh.port.map(String.init) ?? ""
            sshUsername = ssh.username ?? ""
            sshIdentityFile = ssh.identityFile ?? ""
        }
        var options = config.options
        if kind == .turso, let key = options.removeValue(forKey: Self.encryptionKeyName) { (usesEncryptionKey, encryptionKey) = (true, key) }
        parameters = options.sorted { $0.key < $1.key }.map { Parameter(key: $0.key, value: $0.value) }
    }

    private mutating func readHosts(_ hosts: [HostPort]) {
        guard let first = hosts.first else { return }
        if hosts.count > 1 || (kind == .mongodb && !usesSRV) {
            host = hosts.map(\.description).joined(separator: ", ")
        } else {
            host = first.host
            port = first.port == defaultPort || usesSRV ? "" : String(first.port)
        }
    }

    // MARK: What each service has

    var hasHost: Bool { kind.defaultPort != nil }
    /// MongoDB says it next to each host.
    var hasPort: Bool { hasHost && kind != .mongodb }
    var hasDatabase: Bool { kind.engine.hasServers && kind != .memcached }
    /// The path of a Unix socket, which needs no TLS and no tunnel.
    var isSocket: Bool { (kind == .postgres || kind == .mysql) && trimmed(host).hasPrefix("/") }
    /// TLS with all its modes, and SSH. A service is always reached in the same way.
    var hasTransport: Bool { kind.engine.hasServers && !isSocket }
    /// Only the last two modes read the certificate, but one that came in a connection string is never hidden.
    var hasCACertificate: Bool {
        hasTransport && (tlsMode == .verifyCA || tlsMode == .verifyFull || (tlsMode != .disable && !caCertificatePath.isEmpty))
    }
    var hasClientCertificate: Bool { hasTransport && tlsMode != .disable }
    /// Without TLS, libSQL has another usual port.
    var defaultPort: Int? { kind == .turso && tlsMode == .disable ? 80 : kind.defaultPort }

    static func defaultTLSMode(for kind: ServiceKind) -> TLSMode { kind == .turso ? .verifyFull : kind.engine.negotiatesTLS ? .prefer : .disable }

    /// Keeps what the new service also has, and moves the defaults of the old one to those of the new one.
    mutating func change(to kind: ServiceKind) {
        guard kind != self.kind else { return }
        // libSQL has only two modes, and the token must not go in clear text because of the ones of another service.
        if tlsMode == Self.defaultTLSMode(for: self.kind) || kind == .turso { tlsMode = Self.defaultTLSMode(for: kind) }
        if port == kind.defaultPort.map(String.init) { port = "" }
        if !isSocket {
            if self.kind == .mongodb || host.contains(","), let first = hosts?.first ?? Self.addresses(in: host)?.first {
                host = first.host
                port = [self.kind.defaultPort, kind.defaultPort].contains(first.port) ? "" : String(first.port)
            }
            if kind == .mongodb, let port = Self.port(self.port), !host.isEmpty {
                host = HostPort(host: host, port: port).description
                self.port = ""
            }
        }
        usesSRV = false
        // Parameters mean something to one engine only, and drivers may refuse the ones they do not know.
        parameters = []
        self.kind = kind
    }

    /// Splits `host:port` that was pasted in the host field.
    mutating func separatePort() {
        let parts = trimmed(host).split(separator: ":", omittingEmptySubsequences: false)
        guard hasPort, parts.count == 2, Self.port(String(parts[1])) != nil else { return }
        host = String(parts[0])
        port = String(parts[1]) == defaultPort.map(String.init) ? "" : String(parts[1])
    }

    /// A login with IAM sends a password that works for whoever gets it, so it needs a server that proves who it is (PG-4).
    mutating func requireVerifiedServer() {
        if tlsMode != .verifyFull, hasTransport { tlsMode = .verifyFull }
    }

    // MARK: Certificates

    /// Uses the files that the user chose, and removes the parameters that named them.
    mutating func addCertificate(_ files: [Data]) throws(DBError) {
        let named = namedCertificate
        try certificate.add(files)
        if certificate.isEncrypted, certificate.passphrase.isEmpty, let passphrase = named?.passphrase { certificate.passphrase = passphrase }
        guard let identity = certificate.identity else { return }
        var config = ConnectionConfig(name: "", engine: kind.engine, hosts: [HostPort(host: "", port: 0)], options: options)
        config.setClientIdentity(identity)
        parameters.removeAll { !trimmed($0.key).isEmpty && config.options[trimmed($0.key)] == nil }
    }

    /// The files that the connection string named, until the user chooses them.
    var namedCertificate: ClientCertificateFiles? {
        guard certificate.identity == nil, hasTransport else { return nil }
        return ConnectionConfig(name: "", engine: kind.engine, hosts: [HostPort(host: "", port: 0)], options: options).clientCertificateFiles
    }

    // MARK: What the connection gets

    var options: [String: String] {
        Dictionary(parameters.map { (trimmed($0.key), $0.value) }.filter { !$0.0.isEmpty }, uniquingKeysWith: { _, last in last })
    }

    /// See `ConnectionConfig.hostAddresses`.
    var hostAddresses: [String] {
        guard kind.engine.hasServers else { return [] }
        return ConnectionConfig(name: "", engine: kind.engine, hosts: [HostPort(host: "", port: 0)], options: options).hostAddresses
    }

    var service: ConnectionService? {
        switch kind {
        case .postgres, .mysql, .redis, .memcached, .mongodb: return nil
        case .sqlite: return .file(SQLiteFile(path: Self.wholePath(file.path), isReadOnly: file.isReadOnly, isImmutable: file.isImmutable))
        case .d1: return .d1(D1Database(accountID: trimmed(d1.accountID), databaseID: trimmed(d1.databaseID)))
        case .turso: return .libSQL
        case .bigquery:
            let project = trimmed(bigQuery.project), billing = nonEmpty(trimmed(bigQuery.billingProject))
            return .bigQuery(BigQueryProject(project: project, dataset: nonEmpty(trimmed(bigQuery.dataset)), location: nonEmpty(trimmed(bigQuery.location)),
                                             billingProject: billing == project ? nil : billing))
        }
    }

    static func wholePath(_ path: String) -> String {
        let path = trimmed(path)
        return path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path
    }

    var tls: TLSConfig {
        guard hasHost, !isSocket else { return TLSConfig(mode: .disable) }
        return TLSConfig(mode: tlsMode, caCertificatePath: hasCACertificate ? nonEmpty(trimmed(caCertificatePath)) : nil,
                         clientIdentity: hasClientCertificate ? certificate.identity : nil)
    }

    /// Fills the parts of a connection that this value describes. `nil` when there are problems.
    func apply(to config: ConnectionConfig) -> ConnectionConfig? {
        guard problems.isEmpty, let hosts else { return nil }
        var config = config
        (config.engine, config.service, config.hosts, config.usesSRV) = (kind.engine, service, hosts, usesSRV && kind == .mongodb)
        let login = login.credentials(for: kind)
        (config.username, config.password, config.authentication) = (login.username, login.password, login.authentication)
        config.database = hasDatabase ? nonEmpty(kind == .redis ? trimmed(database) : database) : nil
        config.tls = tls
        config.ssh = usesSSH && hasTransport ? SSHConfig(host: trimmed(sshHost), port: Self.port(sshPort), username: nonEmpty(trimmed(sshUsername)),
                                                         identityFile: nonEmpty(trimmed(sshIdentityFile))) : nil
        config.options = options
        if kind == .turso, usesEncryptionKey { config.options[Self.encryptionKeyName] = encryptionKey }
        return config
    }
}

extension ServerFields: Redacted {
    var description: String { "\(kind.displayName) at \(host)" }
}

extension ServerFields.Parameter: Redacted {
    var description: String { key }

    /// Asks the formatter, which leaves secrets out unless told otherwise.
    var isSecret: Bool {
        let config = ConnectionConfig(name: "", engine: .postgres, hosts: [HostPort(host: "localhost", port: 5432)], options: [key: value.isEmpty ? "-" : value])
        return ConnectionStringFormatter.string(from: config, includePassword: true) != ConnectionStringFormatter.string(from: config, includePassword: false)
    }
}
