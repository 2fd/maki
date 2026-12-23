import Foundation

/// Translates between `TLSConfig` and the names each ecosystem uses (CON-4).
enum TLSParameters {
    /// Trying it is only for servers that negotiate it: see `Engine.negotiatesTLS`.
    static func defaultMode(for engine: Engine, host: HostPort) -> TLSMode {
        if engine.negotiatesTLS { return host.isLoopback ? .disable : .prefer }
        // Atlas has no port without TLS, and the options of `mongosh` that say so are easy to leave out of what is copied.
        return engine == .mongodb && host.host.lowercased().hasSuffix(".mongodb.net") ? .verifyFull : .disable
    }

    static func take(from parameters: inout ConnectionParameters, engine: Engine, scheme: ConnectionScheme?, host: HostPort,
                     notes: inout [String], missing: inout Set<MissingField>) -> TLSConfig {
        var requested = takeRequest(from: &parameters, engine: engine, notes: &notes)
        var caPath = parameters.takeAll(authorityNames).first
        if let path = caPath { (caPath, requested) = authority(path, requested, host, &notes, &missing) }

        let impliesTLS = scheme?.impliesTLS == true
        var mode = requested?.mode ?? (impliesTLS ? .verifyFull : caPath != nil ? .verifyCA : defaultMode(for: engine, host: host))
        // `rediss://` cannot be turned off by a parameter; `mongodb+srv://` can (`tls=false`).
        if impliesTLS, engine == .redis, mode == .disable || mode == .prefer { mode = .verifyFull }
        // libpq: with a CA, `require` is the same as `verify-ca`.
        let isRaised = engine == .postgres && caPath != nil && requested?.isPlainRequire == true
        if isRaised { mode = .verifyCA }
        mode = takeVerificationFlags(from: &parameters, mode: mode, isOff: mode == .disable && requested?.mode == .disable, hasOwnAuthority: caPath != nil)
        if isRaised, mode == .verifyCA {
            notes.append("The connection string names a CA certificate, so TLS is set to verify-ca instead of require, as in psql.")
        } else if caPath != nil, mode == .prefer || mode == .require {
            notes.append("The CA certificate is only checked with the TLS modes verify-ca and verify-full.")
        }
        return TLSConfig(mode: mode, caCertificatePath: caPath)
    }

    /// The file with the CA, or `nil` when its certificates are already here.
    private static func authority(_ path: String, _ requested: Request?, _ host: HostPort, _ notes: inout [String],
                                  _ missing: inout Set<MissingField>) -> (path: String?, requested: Request?) {
        // With the authorities of everybody, only the name in the certificate says who the server is.
        let checksAll = Request(mode: .verifyFull)
        let isUnchecked = requested.map { [.disable, .require].contains($0.mode) && !$0.isPlainRequire } ?? false
        // libpq: `sslrootcert=system` means the system roots and forces full verification.
        if path == "system" { return (nil, checksAll) }
        if KnownAuthority.isSystem(path) {
            notes.append("The text names the public certificates of a system. The ones of this Mac are used instead.")
            return (nil, isUnchecked ? requested : checksAll)
        }
        if KnownAuthority.isAmazon(path, for: host) {
            notes.append("The certificates of Amazon for this server come with the app, so the file is not needed.")
            return (nil, isUnchecked ? requested : checksAll)
        }
        let whole = FilePath.expandingHome(path)
        if !FilePath.isWhole(whole), !isUnchecked {
            missing.insert(.caCertificate)
            notes.append("The path of the CA certificate is relative to a folder that only the project knows. Choose the file.")
        }
        return (whole, requested)
    }

    /// What one parameter asks for.
    private struct Request {
        var mode: TLSMode
        /// False when the text also says not to check the certificate, as `no-verify` does.
        var isPlainRequire = false
        /// It names the checks, and does not only turn TLS on.
        var namesChecks = false
        /// False for what only says which certificates are good.
        var turnsOn = true
    }

    /// In order of precedence: a named mode says more than a flag.
    private static let modeNames = ["sslmode", "tlsmode", "ssl", "tls", "usessl", "usetls", "sslenabled", "tlsenabled", "enablessl", "enabletls"] + requirements + ["sslaccept"]
    private static let requirements = ["requiressl", "requiretls", "sslrequired", "tlsrequired"]
    static func isMode(_ key: String) -> Bool { modeNames.contains(ConnectionParameters.normalized(key)) }

    /// A folder is not here: see `parameterProblems`.
    private static let authorityNames = ["sslrootcert", "sslca", "tlscafile", "sslcacerts", "serversslcert", "sslcacert", "sslcafile", "sslcacertfile", "sslcacertpath", "sslcacertificate",
                                         "tlsca", "tlscacert", "tlscacerts", "tlscacertfile", "tlscacertpath", "cacert", "cacertfile", "cacertpath", "cafile"]
    private static let yes: Set = ["true", "1", "on", "yes", "enable", "enabled"]

    private static func takeRequest(from parameters: inout ConnectionParameters, engine: Engine, notes: inout [String]) -> Request? {
        var requests: [Request] = []
        for key in modeNames {
            for value in parameters.takeAll([key]) {
                let name = value.lowercased(), isYes = yes.contains(name)
                switch mode(named: value) {
                case .disable? where requirements.contains(key): continue
                // These flags never asked for certificate checks.
                case .verifyFull? where isYes && requirements.contains(key): requests.append(Request(mode: .require, isPlainRequire: true))
                case .verifyFull? where isYes && key == "usessl" && engine == .mysql: requests.append(Request(mode: .require))
                case let mode?:
                    requests.append(Request(mode: mode, isPlainRequire: ["require", "required"].contains(name), namesChecks: !isYes && (mode == .verifyCA || mode == .verifyFull),
                                            turnsOn: key != "sslaccept"))
                case nil:
                    requests.append(Request(mode: .verifyFull, namesChecks: true))
                    notes.append("The value of “\(key)” is not known. TLS is set to verify-full.")
                }
            }
        }
        guard let first = requests.first else { return nil }
        // Of two that say the opposite, the one that protects. A flag that turns TLS on says less than `sslmode=require`.
        let checks = requests.filter(\.namesChecks), isClear = first.mode == .disable || first.mode == .prefer
        let chosen = checks.first { $0.mode == .verifyFull } ?? checks.first
            ?? (isClear ? requests.first { $0.turnsOn && $0.mode != .disable && $0.mode != .prefer } : nil) ?? first
        if chosen.mode != first.mode { notes.append("The text says more than one thing about TLS. The one that protects more is used.") }
        return chosen
    }

    private static func mode(named value: String) -> TLSMode? {
        let name = value.lowercased().replacingScalars { $0 == "_" ? "-" : $0.isBlank ? "" : nil }
        switch name {
        case "disable", "disabled", "false", "0", "off", "no", "none": return .disable
        case "allow", "prefer", "preferred": return .prefer
        case "require", "required", "skip-verify", "no-verify", "trust", "insecure", "accept-invalid-certs": return .require
        case "verify-ca": return .verifyCA
        case "verify-full", "verify-identity", "strict": return .verifyFull
        default:
            if yes.contains(name) { return .verifyFull }
            // Node clients take a JSON object: `ssl={"rejectUnauthorized":true}`.
            guard name.hasPrefix("{") else { return nil }
            return name.contains("\"rejectunauthorized\":false") ? .require : .verifyFull
        }
    }

    /// - Parameters:
    ///   - isOff: the text turns TLS off. The checks that it asks for as well stay in the parameters, and `parameterProblems` stops the connection.
    ///   - hasOwnAuthority: with the authorities of everybody, the certificate says nothing without its name.
    private static func takeVerificationFlags(from parameters: inout ConnectionParameters, mode: TLSMode, isOff: Bool, hasOwnAuthority: Bool) -> TLSMode {
        /// Of two that say the opposite, the one that protects.
        func check(_ names: String...) -> Bool? {
            guard !isOff || !names.contains(where: { parameters.values(of: $0).contains(where: ConnectionParameters.isOn) }) else { return nil }
            let values = parameters.takeAll(names).map(ConnectionParameters.isOn)
            return values.isEmpty ? nil : values.contains(true)
        }
        let verifies = check("verifyservercertificate"), rejects = check("rejectunauthorized", "sslrejectunauthorized", "tlsrejectunauthorized"), checksName = check("sslcheckhostname")
        // PyMySQL, the clients of TiDB and the ones of MariaDB.
        let checksIdentity = check("sslverifyidentity", "sslverifyservercert"), checksChain = check("sslverifycert")
        let requirements = parameters.values(of: "sslcertreqs"), needsCertificate = requirements.contains(where: requiresCertificate)
        if !(isOff && needsCertificate) { _ = parameters.take("sslcertreqs") }
        let isUnchecked = [parameters.takeFlag("tlsinsecure"), parameters.takeFlag("tlsallowinvalidcertificates"),
                           parameters.takeFlag("trustservercertificate"), verifies.map(!), rejects.map(!)].contains(true)
            || (!requirements.isEmpty && !needsCertificate)
        let isAnyName = parameters.takeFlag("tlsallowinvalidhostnames") == true || checksName == false
        guard !isOff else { return .disable }

        if [checksIdentity, rejects, checksName].contains(true) { return .verifyFull }
        if [checksChain, verifies].contains(true) || needsCertificate { return (hasOwnAuthority && mode != .verifyFull) || isAnyName ? .verifyCA : .verifyFull }
        switch mode {
        case .disable, .prefer, .require: return mode
        case .verifyCA: return isUnchecked ? .require : .verifyCA
        case .verifyFull: return isUnchecked ? .require : isAnyName ? .verifyCA : .verifyFull
        }
    }

    /// `ssl_cert_reqs` of Python, where “optional” is the same as “required” for a client.
    static func requiresCertificate(_ value: String) -> Bool { !["", "0", "none", "cert_none", "ssl.cert_none"].contains(value.lowercased()) }

    /// Parameters that make `take` return `tls` again, without a CA certificate that no check would use.
    static func parameters(for tls: TLSConfig, engine: Engine, usesSRV: Bool, host: HostPort) -> [(key: String, value: String)] {
        let isDefault = tls.mode == defaultMode(for: engine, host: host) && tls.caCertificatePath == nil
        var result: [(key: String, value: String)] = []
        switch engine {
        case .postgres, .memcached:
            if !isDefault { result.append(("sslmode", tls.mode.rawValue)) }
        case .mysql:
            let name = switch tls.mode {
            case .disable: "DISABLED"
            case .prefer: "PREFERRED"
            case .require: "REQUIRED"
            case .verifyCA: "VERIFY_CA"
            case .verifyFull: "VERIFY_IDENTITY"
            }
            if !isDefault { result.append(("ssl-mode", name)) }
        case .redis:
            // The scheme carries the rest: `rediss` verifies everything.
            switch tls.mode {
            case .disable where isDefault, .verifyFull: break
            case .disable, .prefer: result.append(("sslmode", tls.mode.rawValue))
            case .require: result.append(("ssl_cert_reqs", "none"))
            case .verifyCA: result.append(("ssl_check_hostname", "false"))
            }
        case .mongodb:
            switch tls.mode {
            case .disable: if usesSRV || !isDefault { result.append(("tls", "false")) }
            case .prefer: result.append(("sslmode", "prefer"))
            case .require: result += [("tls", "true"), ("tlsAllowInvalidCertificates", "true")]
            case .verifyCA: result += [("tls", "true"), ("tlsAllowInvalidHostnames", "true")]
            case .verifyFull: if !usesSRV { result.append(("tls", "true")) }
            }
        // They are not reached by their address.
        case .sqlite, .bigquery: return []
        }
        // libpq, and `take`, would check the certificate that `require` does not.
        let isUncheckedCA = engine == .postgres && tls.mode == .require
        if let path = tls.caCertificatePath, !isUncheckedCA {
            let key: String? = switch engine {
            case .postgres, .memcached: "sslrootcert"
            case .mysql: "ssl-ca"
            case .redis: "ssl_ca_certs"
            case .mongodb: "tlsCAFile"
            case .sqlite, .bigquery: nil
            }
            if let key { result.append((key, path)) }
        }
        return result
    }
}
