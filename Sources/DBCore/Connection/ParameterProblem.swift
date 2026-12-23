import Foundation

/// A parameter of the connection string that protects the connection and that nobody applies. Without it the connection would be less
/// safe than the text asks for, so the app must not connect until the user resolves it (SVC-2).
public struct ParameterProblem: Error, Sendable, Hashable {
    /// Its name in `ConnectionConfig.options`.
    public var parameter: String
    /// Why, and how to resolve it.
    public var message: String
}

extension ParameterProblem: LocalizedError {
    public var errorDescription: String? { message }
}

extension ConnectionConfig {
    /// Sorted by name. Whoever opens a session has to refuse when there is one, and the form shows them next to the parameters.
    ///
    /// It is not part of `problem`, because connections of older versions can have these parameters.
    public var parameterProblems: [ParameterProblem] {
        guard service == nil else { return [] }
        let applied = AppliedParameters.names(for: engine)
        return options.sorted { $0.key < $1.key }.compactMap { key, value in
            let name = ConnectionParameters.normalized(key)
            guard !applied.contains(name), let message = Protection.message(for: name, value, of: self, key: key) else { return nil }
            return ParameterProblem(parameter: key, message: message)
        }
    }
}

/// The parameters that each driver applies, without `-` nor `_`. A driver that starts to apply one adds it here in the same change: until
/// then the connection is refused, or the user is told that it does nothing.
enum AppliedParameters {
    static func names(for engine: Engine) -> Set<String> {
        switch engine {
        case .mongodb:
            ["authsource", "authmechanism", "replicaset", "directconnection", "appname", "readpreference", RepeatedOption.name, "readconcernlevel", "w",
             "journal", "wtimeoutms", "srvservicename", "loadbalanced"]
        case .postgres: ["channelbinding", "targetsessionattrs", "targetservertype", "options", "connecttimeout", "hostaddr", "sslnegotiation"]
        case .mysql: ["connecttimeout"]
        case .redis, .memcached, .sqlite, .bigquery: []
        }
    }

    /// Engines whose driver goes on to the next host when one does not answer. The others use the first one.
    static let enginesWithSeveralHosts: Set<Engine> = [.mongodb, .postgres]
}

/// Which parameters protect a connection, and what to do about each one.
private enum Protection {
    /// `nil` when ignoring the parameter is safe.
    static func message(for name: String, _ value: String, of config: ConnectionConfig, key: String) -> String? {
        let value = value.lowercased().trimmingCharacters(in: .whitespaces)
        switch name {
        case "channelbinding":
            return ["", "prefer", "disable"].contains(value) ? nil
                : "The connection asks for channel binding, which this version does not check. Remove “\(key)” to connect without that protection."
        case "targetsessionattrs", "targetservertype":
            return ["", "any", "preferstandby", "prefer-standby", "prefersecondary", "preferslave"].contains(value) ? nil
                : "The connection asks for one kind of server, which this version does not check. Remove “\(key)” to use the first host as it is."
        case "options", "sessionvariables", "initcommand", "initsql", "init":
            return restrictsTheSession(value)
                ? "“\(key)” limits what the session can do, and this version does not send it. Remove it, and set the safe mode of the connection instead." : nil
        case "readonly":
            return ConnectionParameters.isOn(value) ? "“\(key)” is not applied. Remove it, and set the safe mode of the connection to read-only instead." : nil
        case "requireauth", "requirepeer":
            return value.isEmpty ? nil : "“\(key)” limits how the server can identify itself, and this version does not check it. Remove it to connect without that protection."
        case "gssencmode":
            return value == "require" ? "Encryption with Kerberos is not supported. Remove “\(key)” and use TLS." : nil
        case "sslcrl", "sslcrldir", "sslcrlpath", "tlscrlfile", "sslcrlfile":
            return value.isEmpty ? nil : "Lists of revoked certificates are not supported. Remove “\(key)” to connect without checking them."
        case "sslfp", "sslfplist", "sslfingerprint", "tlsfingerprint":
            return value.isEmpty ? nil : "The connection only accepts the certificate that “\(key)” tells, which this version does not check. Remove it to connect without that protection."
        case "trustcertificatekeystoreurl", "truststore", "ssltruststore":
            return value.isEmpty ? nil : "Java key stores are not supported. Choose the CA certificate as a PEM file, and remove “\(key)”."
        case "proxyhost", "socksproxyhost":
            return value.isEmpty ? nil : "The connection goes through a proxy, which is not supported. Remove “\(key)” to connect directly."
        case "sslcertmode":
            // What it asks for is in the problem of the certificate, when the text names one.
            return value != "require" || config.tls.clientIdentity != nil || config.clientCertificateFiles != nil ? nil
                : "The connection has to log in with a client certificate, and there is none. Choose its files, or remove “\(key)” to connect without one."
        case _ where ClientCertificateFiles.isName(name):
            // One problem for the certificate and its key.
            let isExplained = ClientCertificateFiles.isKey(name) && config.clientCertificateFiles?.certificate != nil
            return config.tls.clientIdentity != nil || ClientCertificateFiles.areOff(in: config.options) || isExplained || value.isEmpty ? nil
                : "The connection logs in with a client certificate. Choose its files, or remove “\(key)” and what goes with it to connect without one."
        case _ where namesAuthority(name):
            return value.isEmpty || checksCertificate(config) ? nil : "“\(key)” is not supported. Choose the file of the CA certificate, or remove it to connect without that protection."
        case _ where isVersion(name):
            // The app never uses anything older than TLS 1.2. Python writes `TLSv1_3`.
            let versions = value.replacing("_", with: ".")
            return versions.contains("1.3") && !versions.contains("1.2") ? "This version cannot require TLS 1.3. Remove “\(key)” to accept TLS 1.2 too." : nil
        case _ where asksForChecks(name, value):
            // The certificate alone is enough when nothing asks for its name.
            return config.tls.mode == .verifyFull || (name == "sslverifycert" && checksCertificate(config)) ? nil
                : "“\(key)” asks to check who the server is, and the TLS mode of the connection does not do it. Choose verify-full, or remove it to connect without that protection."
        default:
            return nil
        }
    }

    private static func restrictsTheSession(_ value: String) -> Bool {
        ["read_only", "read only", "readonly", "role", "session_authorization", "row_security", "sql_safe_updates"].contains(where: value.contains)
    }

    /// Against authorities that not everybody can get a certificate from, or with its name.
    private static func checksCertificate(_ config: ConnectionConfig) -> Bool {
        config.tls.mode == .verifyFull || (config.tls.mode == .verifyCA && config.tls.caCertificatePath?.isEmpty == false)
    }

    private static func isAboutTLS(_ name: String) -> Bool { ["ssl", "tls", "cert"].contains(where: name.contains) }

    /// A folder, or the certificates themselves. `TLSParameters` reads the ones that name a file.
    private static func namesAuthority(_ name: String) -> Bool {
        ["sslca", "tlsca", "sslroot", "tlsroot", "cacert"].contains(where: name.hasPrefix) && !name.contains("cache")
    }

    private static func isVersion(_ name: String) -> Bool {
        isAboutTLS(name) && (name.contains("version") || name.contains("protocol")) && !name.contains("max")
    }

    /// Every client has its own name for it: `ssl_verify_cert`, `tlsVerify`, `verify_ssl`, `sslVerifyPeer`. `TLSParameters` reads the ones that are known,
    /// and leaves them here when the text also turns TLS off.
    private static func asksForChecks(_ name: String, _ value: String) -> Bool {
        if name == "sslcertreqs" { return TLSParameters.requiresCertificate(value) }
        guard name.contains("rejectunauthorized") || name == "sslcheckhostname" || (isAboutTLS(name) && name.contains("verif")) else { return false }
        let isOn = ConnectionParameters.isOn(value) && !["", "none", "optional", "disable", "disabled", "never"].contains(value)
        // `tls_insecure_skip_verify`
        return isOn != ["skip", "insecure", "noverif", "disable"].contains(where: name.contains)
    }
}

/// The files of the client certificate that a connection string names. They are only names: the user has to choose the files.
public struct ClientCertificateFiles: Sendable, Hashable, Redacted {
    /// With the key too, when `privateKey` is `nil`.
    public var certificate: String?
    public var privateKey: String?
    public var passphrase: String?
    public var description: String { "files of a client certificate" }

    private static let certificates = ["sslcert", "tlscertificatekeyfile", "sslpemkeyfile", "sslclientcertificatekeyfile", "sslcertfile", "clientcertificatekeystoreurl",
                                       "tlscert", "tlscertfile", "sslcertpath", "tlscertpath", "sslclientcert", "tlsclientcert", "sslcertificate", "tlscertificate"]
    private static let keys = ["sslkey", "sslkeyfile", "tlskey", "tlskeyfile", "sslkeypath", "tlskeypath", "sslclientkey", "tlsclientkey"]
    private static let passphrases = ["sslpassword", "tlscertificatekeyfilepassword", "sslpemkeypassword", "sslkeyfilepassword", "clientcertificatekeystorepassword"]

    static func isKey(_ normalized: String) -> Bool { keys.contains(normalized) }
    /// Without the ones of passphrases, which do nothing by themselves.
    static func isName(_ normalized: String) -> Bool { certificates.contains(normalized) || keys.contains(normalized) }

    fileprivate init?(_ options: [String: String]) {
        func value(_ names: [String]) -> String? {
            options.first { names.contains(ConnectionParameters.normalized($0.key)) && !$0.value.isEmpty }?.value
        }
        (certificate, privateKey, passphrase) = (value(Self.certificates), value(Self.keys), value(Self.passphrases))
        if certificate == nil, privateKey == nil { return nil }
    }

    fileprivate static func isParameter(_ key: String) -> Bool {
        let name = ConnectionParameters.normalized(key)
        return isName(name) || passphrases.contains(name) || name == "sslcertmode"
    }

    /// The text says not to send any.
    fileprivate static func areOff(in options: [String: String]) -> Bool {
        options.contains { ConnectionParameters.normalized($0.key) == "sslcertmode" && $0.value.lowercased() == "disable" }
    }
}

extension ConnectionConfig {
    public var clientCertificateFiles: ClientCertificateFiles? { ClientCertificateFiles(options) }

    /// Uses the certificate that the user chose, instead of the files that the connection string named.
    public mutating func setClientIdentity(_ identity: ClientIdentity) {
        tls.clientIdentity = identity
        options = options.filter { !ClientCertificateFiles.isParameter($0.key) }
    }
}

/// What the form says about the parameters that do nothing, without being a danger (SVC-2).
enum UnusedParameters {
    /// Only these are named: with an unescaped password, what looks like a parameter can be a part of it.
    private static let known = LibpqConninfo.keywords.union([
        "charset", "collation", "schema", "currentSchema", "search_path", "pgbouncer", "connection_limit", "pool_timeout", "pool_mode", "sslmode", "socket_timeout",
        "statement_cache_size", "prepareThreshold", "serverTimezone", "characterEncoding", "useUnicode", "allowPublicKeyRetrieval", "autoReconnect",
        "connectTimeout", "socketTimeout", "loginTimeout", "connectionTimeZone", "timezone", "retryWrites", "retryReads", "maxPoolSize", "minPoolSize",
        "maxIdleTimeMS", "connectTimeoutMS", "socketTimeoutMS", "serverSelectionTimeoutMS", "compressors", "ssl_min_version", "protocol", "parseTime",
        "socketFactory", "sslfactory", "reWriteBatchedInserts", "default-auth", "defaultAuthenticationPlugin", "uuidRepresentation", "localThresholdMS",
        "heartbeatFrequencyMS", "readConcernLevel", "maxStalenessSeconds",
    ])
    /// They only say who connects, or what every driver of this app does anyway.
    private static let silent: Set = ["applicationname", "fallbackapplicationname", "appname", "clientencoding", "sslsni", "retrywrites", "retryreads",
                                      "sslpassword", "tlscertificatekeyfilepassword"]

    static func note(for options: [String: String], engine: Engine, problems: [ParameterProblem]) -> String? {
        let applied = AppliedParameters.names(for: engine).union(silent), asksForCertificate = !ClientCertificateFiles.areOff(in: options)
        let unused = options.keys.filter { key in
            !applied.contains(ConnectionParameters.normalized(key)) && !problems.contains { $0.parameter == key }
                // The form asks for these files, or already has them.
                && !(asksForCertificate && ClientCertificateFiles.isParameter(key))
        }
        guard !unused.isEmpty else { return nil }
        var names = unused.filter(known.contains).sorted().prefix(6).map { "“\($0)”" }
        let others = unused.count - names.count
        guard !names.isEmpty else {
            return others == 1 ? "One parameter of the text is kept, but does nothing here." : "\(others) parameters of the text are kept, but do nothing here."
        }
        if others > 0 { names.append(others == 1 ? "another one" : "\(others) others") }
        return (unused.count == 1 ? "This parameter is kept, but does nothing here: " : "These parameters are kept, but do nothing here: ")
            + "\(names.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))))."
    }
}
