import DBCore
import Foundation

/// What is wrong with the fields, in words that tell the user what to do.
extension ServerFields {
    var problems: [FormField: String] {
        var problems = problemsOfPlace
        for (field, problem) in login.problems(for: kind, isRequired: needsLogin) { problems[.login(field)] = problem }
        problems.merge(problemsOfTransport) { first, _ in first }
        if hasDatabase, let problem = LoginFields.zeroByte(in: database) { problems[.database] = problem }
        if parameters.contains(where: { trimmed($0.key).isEmpty && !$0.value.isEmpty }) {
            problems[.parameters] = "Type a name for each parameter, or remove it."
        } else if hasRepeatedParameters {
            problems[.parameters] = "Two parameters have the same name. Remove one."
        } else if !parameterProblems.isEmpty {
            problems[.parameters] = Self.unresolvedParameters
        }
        return problems
    }

    static let unresolvedParameters = "The connection cannot be used until the marked parameters are resolved."

    /// D1 and the cloud of Turso let nobody in without a token.
    private var needsLogin: Bool { kind == .d1 || (kind == .turso && trimmed(host).lowercased().hasSuffix(".turso.io")) }

    /// By the name of the parameter: the ones that would leave the connection less safe than the text asked for (SVC-2).
    var parameterProblems: [String: String] {
        guard kind.engine.hasServers else { return [:] }
        let config = ConnectionConfig(name: "", engine: kind.engine, hosts: hosts.flatMap { $0.isEmpty ? nil : $0 } ?? [HostPort(host: "localhost", port: 1)],
                                      tls: tls, options: options)
        return Dictionary(config.parameterProblems.map { ($0.parameter, $0.message) }) { first, _ in first }
    }

    private var hasRepeatedParameters: Bool {
        let names = parameters.map { trimmed($0.key) }.filter { !$0.isEmpty }
        return Set(names).count < names.count
    }

    // MARK: Place

    private var problemsOfPlace: [FormField: String] {
        switch kind {
        case .postgres, .mysql, .redis, .memcached, .mongodb: problemsOfServer
        case .turso: problemsOfServer.merging(problemsOfEncryption) { first, _ in first }
        case .sqlite: problemOfFile.map { [.file: $0] } ?? [:]
        case .d1: problemsOfD1
        case .bigquery: problemsOfProject
        }
    }

    private var problemsOfServer: [FormField: String] {
        var problems: [FormField: String] = [:]
        if hasPort, !trimmed(port).isEmpty, Self.port(port) == nil { problems[.port] = "The port must be a number from 1 to 65535." }
        if trimmed(host).isEmpty {
            problems[.host] = "Type a host."
        } else if hosts == nil, problems[.port] == nil {
            problems[.host] = isSocket ? "Use the whole path of the socket, with at most \(Self.maximumSocketLength) characters."
                : kind == .mongodb && !usesSRV ? "Use names or IP addresses with an optional port, separated by commas."
                : "Use a name or an IP address, without the port."
        }
        if kind == .redis, !trimmed(database).isEmpty, Int(trimmed(database)).map({ $0 < 0 }) ?? true {
            problems[.database] = "Redis databases are numbers, starting at 0."
        }
        return problems
    }

    /// Of libSQL. The key travels with each request, as the token does.
    private var problemsOfEncryption: [FormField: String] {
        var problems: [FormField: String] = [:]
        if usesEncryptionKey, trimmed(encryptionKey).isEmpty { problems[.encryptionKey] = "Type the key of the database." }
        if tlsMode == .disable, !trimmed(login[tokenOf: kind]).isEmpty || usesEncryptionKey, let problem = problemOfClearText { problems[.tls] = problem }
        return problems
    }

    /// Why a secret cannot go to this host without TLS (TUR-1). What only Docker knows can be another computer for the DNS of the network.
    var problemOfClearText: String? {
        guard kind == .turso, tlsMode == .disable, let host = hosts?.first else { return nil }
        let isThisMac = host.isLoopback && !["host.docker.internal", "0.0.0.0"].contains(host.host.lowercased())
        return isThisMac ? nil : "A token is only sent without TLS to this Mac. Turn on TLS."
    }

    private var problemOfFile: String? {
        let path = Self.wholePath(file.path)
        if path.isEmpty { return "Choose a database file." }
        if !path.hasPrefix("/") { return "Type the whole path of the file, starting with “/”." }
        if path.hasSuffix("/") { return "This is a folder. Choose a file." }
        if let problem = LoginFields.zeroByte(in: path) { return problem }
        do {
            guard case .file(let read) = try ConnectionStringParser.parse(sqliteFile: path).config.service else { return "Choose a database file." }
            return read.path == path ? nil : "This file belongs to “\(displayable(read.name, limit: 80))”. Choose that one."
        } catch {
            return error.localizedDescription
        }
    }

    private var problemsOfD1: [FormField: String] {
        var problems: [FormField: String] = [:]
        let account = trimmed(d1.accountID), database = trimmed(d1.databaseID)
        if account.utf8.count != 32 || !account.utf8.allSatisfy({ Character(Unicode.Scalar($0)).isHexDigit }) {
            problems[.accountID] = account.isEmpty ? "Type the account ID." : "The account ID has 32 characters: digits, and letters from a to f."
        }
        if database.utf8.count != 36 || UUID(uuidString: database) == nil {
            problems[.databaseID] = database.isEmpty ? "Type the database ID." : "This is not a database ID. It is not the name: copy the ID from the page of the database."
        }
        return problems
    }

    /// The parser keeps only the names that BigQuery can have.
    private var problemsOfProject: [FormField: String] {
        guard case .bigQuery(let typed) = service, !typed.project.isEmpty else { return [.project: "Type the project."] }
        let config = ConnectionConfig(service: .bigQuery(typed), authentication: .google(GoogleCredentials(source: .authorizedUser)))
        guard case .bigQuery(let read) = try? config.readBack().config.service, read.project == typed.project else {
            return [.project: "Use the ID of the project, not its name: letters, digits and dashes."]
        }
        var problems: [FormField: String] = [:]
        if read.dataset != typed.dataset { problems[.dataset] = "Use only letters, digits and “_”, without the project." }
        if read.location != typed.location { problems[.location] = "Use the name of a region, such as EU or us-east1." }
        if read.billingProject != typed.billingProject { problems[.billingProject] = "Use the ID of the project: letters, digits and dashes." }
        return problems
    }

    // MARK: Transport

    private var problemsOfTransport: [FormField: String] {
        guard hasTransport else { return isSocket && login.usesIAM(for: kind) ? [.host: "A login with IAM needs the address of the server, not a socket."] : [:] }
        var problems: [FormField: String] = [:]
        if login.usesIAM(for: kind), let problem = problemOfIAM(login) { problems[.tls] = problem }
        if hasCACertificate, let problem = Self.problemOfPath(caCertificatePath) { problems[.caCertificate] = problem }
        // Anybody can get a certificate from the ones that macOS trusts. The ones of Amazon come with the app.
        if tlsMode == .verifyCA, trimmed(caCertificatePath).isEmpty, !AmazonDatabaseHost.isCovered(trimmed(host)) {
            problems[.caCertificate] = "Choose the CA certificate of the server, or the TLS mode that also checks the host."
        }
        if hasClientCertificate {
            problems[.clientCertificate] = certificate.problem
            problems[.passphrase] = certificate.problemOfPassphrase
        }
        guard usesSSH else { return problems }
        if let problem = Self.problemOfSSHName(sshHost) { problems[.sshHost] = trimmed(sshHost).isEmpty ? "Type the SSH host." : problem }
        if !trimmed(sshUsername).isEmpty, let problem = Self.problemOfSSHName(sshUsername) { problems[.sshUsername] = problem }
        if !trimmed(sshPort).isEmpty, Self.port(sshPort) == nil { problems[.sshPort] = "The port must be a number from 1 to 65535." }
        if trimmed(sshIdentityFile).hasPrefix("-") { problems[.sshIdentityFile] = "Type the path of a private key." }
        return problems
    }

    /// Whoever gets the password of IAM can use it, so the server has to prove who it is (PG-4).
    func problemOfIAM(_ login: LoginFields) -> String? {
        if tlsMode == .verifyFull { return nil }
        // Each instance of Cloud SQL has an authority of its own.
        if login.method(for: kind) == .googleIAM {
            return tlsMode == .verifyCA && !trimmed(caCertificatePath).isEmpty ? nil
                : "A login with IAM needs TLS that checks the host, or the CA certificate of the instance."
        }
        return "A login with IAM needs TLS that checks the certificate and the host."
    }

    /// A relative one means nothing outside of the folder of a project.
    private static func problemOfPath(_ path: String) -> String? {
        let path = trimmed(path)
        if let problem = LoginFields.zeroByte(in: path) { return problem }
        return path.isEmpty || path.hasPrefix("/") || path.hasPrefix("~/") ? nil : "Choose the file, or type its whole path."
    }

    /// `ssh` would read a leading dash as an option.
    private static func problemOfSSHName(_ text: String) -> String? {
        let text = trimmed(text)
        let isValid = !text.isEmpty && !text.hasPrefix("-")
            && text.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.numericType != nil || ".-_:@%+[]".unicodeScalars.contains($0) }
        return isValid ? nil : "Use only letters, digits, dots and dashes."
    }

    // MARK: Hosts

    /// Of a `sockaddr_un`, without the zero at the end.
    private static let maximumSocketLength = 103

    /// `nil` when something in the address is not valid. Empty for a service without one.
    var hosts: [HostPort]? {
        guard hasHost, let usual = defaultPort else { return [] }
        let text = trimmed(host)
        if kind == .mongodb, !usesSRV { return Self.addresses(in: text) }
        guard let port = hasPort && !trimmed(port).isEmpty ? Self.port(port) : usual else { return nil }
        if isSocket {
            let isValid = text.utf8.count <= Self.maximumSocketLength && !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
            return isValid ? [HostPort(host: text, port: port)] : nil
        }
        if kind == .postgres, text.contains(",") {
            let names = text.split(separator: ",", omittingEmptySubsequences: false).map { trimmed(String($0)) }
            guard let addresses = Self.addresses(in: text), addresses.count == names.count else { return nil }
            // The field for the port is for the ones that say none.
            return zip(names, addresses).map { HostPort(host: $1.host, port: Self.hasPort($0) ? $1.port : port) }
        }
        let isBareIPv6 = text.contains(":") && !text.hasSuffix("]")
        guard let addresses = Self.addresses(in: isBareIPv6 ? "[\(text)]" : text), addresses.count == 1 else { return nil }
        return [HostPort(host: addresses[0].host, port: port)]
    }

    private static func hasPort(_ name: String) -> Bool {
        name.hasPrefix("[") ? !name.hasSuffix("]") : name.count(where: { $0 == ":" }) == 1
    }

    /// The parser of connection strings owns the rules for host names.
    static func addresses(in text: String) -> [HostPort]? {
        let names = text.split(separator: ",", omittingEmptySubsequences: false).map { trimmed(String($0)) }
        let text = names.joined(separator: ",")
        // Characters that would end the host part of a URI, or that the parser takes for quotes or separators and removes.
        guard (1...4096).contains(text.utf8.count), !text.contains(where: { "/?#@\\\"'`“”‘’«»<>;()&".contains($0) || $0.isWhitespace }),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              !names.contains(where: { $0.isEmpty || $0.hasPrefix(":") }),
              // Empty when the text only has something to fill in.
              let hosts = try? ConnectionStringParser.parse("mongodb://\(text.replacing("%", with: "%25"))").config.hosts, !hosts.isEmpty else { return nil }
        return hosts
    }

    static func port(_ text: String) -> Int? {
        let text = trimmed(text)
        guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(text), (1...65535).contains(port) else { return nil }
        return port
    }
}
