import DBCore
import Foundation
import Network
import Security

/// Opens the transport of a `ByteStream`: TCP, the STARTTLS prelude, TLS and its verification.
struct Connector: Sendable {
    /// Owns the connection: an outcome that arrives after a timeout is dropped, and that must close it.
    final class Transport: Sendable {
        let connection: NWConnection
        /// `nil` in plaintext.
        let peerCertificateSHA256: Data?
        let isEncrypted: Bool
        let preludeData: Data?

        init(_ connection: NWConnection, encryptedBy record: TLSAttempt.Record? = nil) {
            self.connection = connection
            isEncrypted = record != nil
            peerCertificateSHA256 = record?.peerCertificateSHA256
            guard let captures = record?.captures, !captures.isEmpty else { preludeData = nil; return }
            preludeData = captures.count == 1 ? captures.first?.value : captures[connection.currentPath?.remoteEndpoint]
        }

        deinit { connection.cancel() }
    }

    private enum TLSOutcome {
        case connected(Transport)
        case refused
    }

    let endpoint: HostPort
    let tls: TLSConfig
    let serverName: String
    let prelude: (any StartTLSPrelude)?
    let timeout: Duration

    /// Milliseconds that a server may ignore a TLS handshake in `prefer` mode before it counts as one without TLS. Redis does that:
    /// it waits for the end of what it takes for a command. A TLS server answers in one round trip.
    private static let silenceLimit: UInt64 = 3000

    func open() async throws -> Transport {
        guard !endpoint.host.isEmpty else { throw DBError.connection("The host is empty.") }
        guard (1...65535).contains(endpoint.port) else { throw DBError.connection("\(endpoint.port) is not a valid port.") }
        guard tls.mode != .disable else { return try await limited { try await openPlaintext() } }

        let verifier = try CertificateVerifier(tls, serverName: serverName)
        let attempt = TLSAttempt(prelude: prelude, silenceLimit: tls.mode == .prefer && prelude == nil ? Self.silenceLimit : nil)
        return try await limited(attempt) {
            switch try await openTLS(attempt, verifier) {
            case .connected(let transport): return transport
            case .refused where tls.mode == .prefer: return try await openPlaintext()
            case .refused: throw DBError.tls("The server at \(endpoint) does not support TLS.")
            }
        }
    }

    private func limited(_ attempt: TLSAttempt? = nil, _ operation: @escaping @Sendable () async throws -> Transport) async throws -> Transport {
        try await withTimeout(timeout, attempt?.snapshot.isTransportConnected == true
            ? "\(endpoint) accepted the connection but did not complete the TLS handshake in time."
            : "\(endpoint) did not answer in time.", operation: operation)
    }

    private func openPlaintext() async throws -> Transport {
        let connection = makeConnection([])
        do {
            try await start(connection, on: Self.makeQueue())
        } catch let error as NWError {
            throw explain(error, connection)
        }
        return Transport(connection)
    }

    private func openTLS(_ attempt: TLSAttempt, _ verifier: CertificateVerifier) async throws -> TLSOutcome {
        let queue = Self.makeQueue()
        let connection = makeConnection([tlsOptions(attempt, verifier, queue), StartTLSFramer.options(for: attempt)])
        do {
            try await start(connection, on: queue)
        } catch let error as NWError {
            let record = attempt.snapshot
            if let failure = record.failure { throw failure }
            if record.isRefused { return .refused }
            let hungUp = record.isTransportConnected && error.isDisconnection
            if prelude == nil, record.answer == .other || record.answer == .none && hungUp { return .refused }
            if hungUp { throw NetworkErrors.closedByServer }
            throw explain(error, connection)
        }
        let record = attempt.snapshot
        let transport = Transport(connection, encryptedBy: record)
        // Fail closed if TLS was ever set up without asking the verifier.
        guard record.isVerified else { throw DBError.tls("The server certificate was not checked.") }
        return .connected(transport)
    }

    /// Throws `NWError` when the connection fails and `DBError` when it is cancelled.
    private func start(_ connection: NWConnection, on queue: DispatchQueue) async throws {
        let outcome = OneShot<NWError?>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: outcome.resolve(.success(nil))
            // `waiting` would retry when the network changes; an interactive client reports the problem instead.
            case .waiting(let error), .failed(let error): outcome.resolve(.success(error))
            case .cancelled: outcome.resolve(.failure(.cancelled))
            case .setup, .preparing: break
            @unknown default: break
            }
        }
        connection.start(queue: queue)
        do {
            if let error = try await outcome.value() { throw error }
            connection.stateUpdateHandler = nil
        } catch {
            connection.stateUpdateHandler = nil
            connection.cancel()
            throw error
        }
    }

    private func explain(_ error: NWError, _ connection: NWConnection) -> DBError {
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return .connection("macOS blocks local network access for \(AppIdentity.appName). "
                + "Allow it in System Settings, Privacy & Security, Local Network.")
        }
        return NetworkErrors.unreachable(endpoint, error)
    }

    private static func makeQueue() -> DispatchQueue { DispatchQueue(label: "Maki.ByteStream") }

    private func makeConnection(_ protocols: [NWProtocolOptions]) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.keepaliveInterval = 15
        tcp.keepaliveCount = 4
        // What was sent on a connection that died without a sign. By itself, macOS insists for minutes.
        tcp.connectionDropTime = 20
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.defaultProtocolStack.applicationProtocols = protocols
        parameters.preferNoProxies = true
        let port = NWEndpoint.Port(rawValue: UInt16(clamping: endpoint.port)) ?? .any
        return NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
    }

    private func tlsOptions(_ attempt: TLSAttempt, _ verifier: CertificateVerifier, _ queue: DispatchQueue) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        // A resumed session skips the certificate check, and the cache does not know that the mode or CA changed.
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        // SNI carries names only (RFC 6066).
        if !serverName.isEmpty, IPAddress(serverName) == nil {
            sec_protocol_options_set_tls_server_name(security, serverName)
        }
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
            let problem = verifier.problem(with: trust)
            let fingerprint = CertificateVerifier.leafCertificate(of: trust).map(CertificateVerifier.fingerprint)
            attempt.update {
                $0.peerCertificateSHA256 = fingerprint
                $0.failure = problem
                $0.isVerified = problem == nil
            }
            complete(problem == nil)
        }, queue)
        return options
    }
}

private extension NWError {
    /// On an established transport: the peer went away, as opposed to TLS failing. The system code varies with the moment.
    var isDisconnection: Bool {
        switch self {
        case .posix, .tls(errSSLClosedAbort), .tls(errSSLClosedNoNotify), .tls(errSSLClosedGraceful): true
        default: false
        }
    }
}
