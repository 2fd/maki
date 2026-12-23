import Foundation

/// Translates between `TLSConfig` and the names each ecosystem uses (CON-4).
enum TLSParameters {
    /// SQL servers negotiate TLS, so trying it costs nothing. The others cannot: the port either speaks TLS or it does not.
    static func defaultMode(for engine: Engine, host: HostPort) -> TLSMode {
        engine.isSQL && !host.isLoopback ? .prefer : .disable
    }

    static func take(from parameters: inout ConnectionParameters, engine: Engine, scheme: ConnectionScheme?, host: HostPort,
                     notes: inout [String]) -> TLSConfig {
        var requested = takeRequestedMode(from: &parameters, notes: &notes)
        var caPath = parameters.take("sslrootcert", "sslca", "tlscafile", "sslcacerts", "serversslcert")
        // libpq: `sslrootcert=system` means the system roots and forces full verification.
        if caPath == "system" { (caPath, requested) = (nil, (.verifyFull, false)) }

        let impliesTLS = scheme?.impliesTLS == true
        var mode = requested?.mode ?? (impliesTLS ? .verifyFull : caPath != nil ? .verifyCA : defaultMode(for: engine, host: host))
        // `rediss://` cannot be turned off by a parameter; `mongodb+srv://` can (`tls=false`).
        if impliesTLS, engine == .redis, mode == .disable || mode == .prefer { mode = .verifyFull }
        // libpq: with a CA, `require` is the same as `verify-ca`.
        let isRaised = engine == .postgres && caPath != nil && requested?.isPlainRequire == true
        if isRaised { mode = .verifyCA }
        mode = takeVerificationFlags(from: &parameters, mode: mode)
        if isRaised, mode == .verifyCA {
            notes.append("The connection string names a CA certificate, so TLS is set to verify-ca instead of require, as in psql.")
        } else if caPath != nil, mode == .prefer || mode == .require {
            notes.append("The CA certificate is only checked with the TLS modes verify-ca and verify-full.")
        }
        return TLSConfig(mode: mode, caCertificatePath: caPath)
    }

    /// `isPlainRequire` is false when the text also says not to check the certificate, as `no-verify` does.
    private static func takeRequestedMode(from parameters: inout ConnectionParameters,
                                          notes: inout [String]) -> (mode: TLSMode, isPlainRequire: Bool)? {
        var requested: (mode: TLSMode, isPlainRequire: Bool)?
        // In order of precedence: a named mode says more than a flag.
        for key in ["sslmode", "ssl", "tls", "usessl", "requiressl", "sslaccept"] {
            guard let value = parameters.take(key), requested == nil else { continue }
            switch (key, mode(named: value)) {
            // These flags never asked for certificate checks.
            case ("usessl", .verifyFull?): requested = (.require, false)
            case ("requiressl", .verifyFull?): requested = (.require, true)
            case ("requiressl", .disable?): continue
            case (_, let mode?): requested = (mode, ["require", "required"].contains(value.lowercased()))
            case (_, nil):
                requested = (.verifyFull, false)
                notes.append("The value of “\(key)” is not known. TLS is set to verify-full.")
            }
        }
        return requested
    }

    private static func mode(named value: String) -> TLSMode? {
        let name = value.lowercased().replacingScalars { $0 == "_" ? "-" : $0.isBlank ? "" : nil }
        switch name {
        case "disable", "disabled", "false", "0", "off", "no", "none": return .disable
        case "allow", "prefer", "preferred": return .prefer
        case "require", "required", "skip-verify", "no-verify", "trust", "insecure", "accept-invalid-certs": return .require
        case "verify-ca": return .verifyCA
        case "verify-full", "verify-identity", "strict", "true", "1", "on", "yes": return .verifyFull
        default:
            // Node clients take a JSON object: `ssl={"rejectUnauthorized":true}`.
            guard name.hasPrefix("{") else { return nil }
            return name.contains("\"rejectunauthorized\":false") ? .require : .verifyFull
        }
    }

    private static func takeVerificationFlags(from parameters: inout ConnectionParameters, mode: TLSMode) -> TLSMode {
        let verifies = parameters.takeFlag("verifyservercertificate")
        let requirement = parameters.take("sslcertreqs")?.lowercased() ?? ""
        let insecure = [parameters.takeFlag("tlsinsecure"), parameters.takeFlag("tlsallowinvalidcertificates"),
                        parameters.takeFlag("trustservercertificate"), verifies.map(!)].contains(true)
            || requirement.hasSuffix("none") || requirement.hasSuffix("optional")
        let anyHostname = parameters.takeFlag("tlsallowinvalidhostnames") == true || parameters.takeFlag("sslcheckhostname") == false
        switch mode {
        case .disable: return .disable
        case .prefer, .require: return verifies == true && !insecure ? .verifyCA : mode
        case .verifyCA: return insecure ? .require : .verifyCA
        case .verifyFull: return insecure ? .require : anyHostname ? .verifyCA : .verifyFull
        }
    }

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
        }
        // libpq, and `take`, would check the certificate that `require` does not.
        let isUncheckedCA = engine == .postgres && tls.mode == .require
        if let path = tls.caCertificatePath, !isUncheckedCA {
            let key = switch engine {
            case .postgres, .memcached: "sslrootcert"
            case .mysql: "ssl-ca"
            case .redis: "ssl_ca_certs"
            case .mongodb: "tlsCAFile"
            }
            result.append((key, path))
        }
        return result
    }
}
