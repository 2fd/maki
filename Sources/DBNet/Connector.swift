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
        let peerCertificate: Data?
        let isEncrypted: Bool
        let preludeData: Data?

        init(_ connection: NWConnection, encryptedBy record: TLSAttempt.Record? = nil) {
            self.connection = connection
            isEncrypted = record != nil
            peerCertificate = record?.peerCertificate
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
    /// For ALPN.
    let applicationProtocol: String?
    let timeout: Duration

    /// Milliseconds that a server may ignore a TLS handshake in `prefer` mode before it counts as one without TLS. Redis does that:
    /// it waits for the end of what it takes for a command. A TLS server answers in one round trip.
    private static let silenceLimit: UInt64 = 3000

    func open() async throws -> Transport {
        guard !endpoint.host.isEmpty else { throw DBError.connection("The host is empty.") }
        guard (1...65535).contains(endpoint.port) else { throw DBError.connection("\(endpoint.port) is not a valid port.") }
        guard tls.mode == .verifyFull || tls.caCertificatePath != CertificateVerifier.systemAuthorities else {
            throw DBError.tls("The CA certificates of the system only protect with the TLS mode verify-full.")
        }
        // Without the negotiation, nothing says whether the server refused TLS or somebody in the middle did.
        guard applicationProtocol == nil || prelude != nil || tls.mode != .prefer && tls.mode != .disable else {
            throw DBError.tls("Starting with TLS right away needs the TLS mode require or a stricter one.")
        }
        guard tls.mode != .disable else { return try await limited { try await openPlaintext() } }

        let verifier = try CertificateVerifier(tls, serverName: serverName)
        let attempt = TLSAttempt(prelude: prelude, silenceLimit: tls.mode == .prefer && prelude == nil ? Self.silenceLimit : nil)
        return try await limited(attempt) {
            let certificate = if let identity = tls.clientIdentity { try await ClientCertificate.load(identity) } else { ClientCertificate?.none }
            switch try await openTLS(attempt, verifier, certificate) {
            case .connected(let transport): return transport
            case .refused where tls.mode == .prefer: return try await openPlaintext()
            case .refused: throw DBError.tls("The server at \(endpoint) does not support TLS.")
            }
        }
    }

    static func openSocket(_ path: String, timeout: Duration) async throws -> Transport {
        let name = ServerText.clean(path, limit: 200)
        // The system would cut a longer one and connect to another socket.
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DBError.connection("“\(name)” is not a valid path for a socket.")
        }
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        return try await withTimeout(timeout, "The program that listens at “\(name)” did not answer in time.") {
            do {
                try await start(connection, on: makeQueue())
            } catch let error as NWError {
                throw switch error {
                case .posix(.ENOENT): DBError.connection("There is no socket at “\(name)”. Check that its program is running.")
                case .posix(.ECONNREFUSED): DBError.connection("Nothing listens at “\(name)”. Check that its program is running.")
                case .posix(.EACCES), .posix(.EPERM): DBError.connection("The socket “\(name)” belongs to another user.")
                default: DBError.connection("Could not connect to the socket “\(name)”.")
                }
            }
            return Transport(connection)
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
            try await Self.start(connection, on: Self.makeQueue())
        } catch let error as NWError {
            throw explain(error, connection)
        }
        return Transport(connection)
    }

    private func openTLS(_ attempt: TLSAttempt, _ verifier: CertificateVerifier, _ certificate: ClientCertificate?) async throws -> TLSOutcome {
        let queue = Self.makeQueue()
        let options = tlsOptions(attempt, verifier, queue)
        try certificate?.apply(to: options.securityProtocolOptions)
        let connection = makeConnection([options, StartTLSFramer.options(for: attempt)])
        do {
            try await Self.start(connection, on: queue)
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
        // A server of another protocol could take the bytes of this one for its own (ALPACA). libpq asks for the same.
        guard applicationProtocol == nil || prelude != nil || Self.negotiatedProtocol(of: connection) == applicationProtocol else {
            throw DBError.tls("The server at \(endpoint) does not accept TLS right away for this protocol. Use the normal negotiation.")
        }
        return .connected(transport)
    }

    private static func negotiatedProtocol(of connection: NWConnection) -> String? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let name = sec_protocol_metadata_copy_negotiated_protocol(metadata.securityProtocolMetadata) else { return nil }
        defer { free(UnsafeMutableRawPointer(mutating: name)) }
        return String(cString: name)
    }

    /// Throws `NWError` when the connection fails and `DBError` when it is cancelled.
    private static func start(_ connection: NWConnection, on queue: DispatchQueue) async throws {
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
        if let applicationProtocol { sec_protocol_options_add_tls_application_protocol(security, applicationProtocol) }
        sec_protocol_options_set_verify_block(security, { _, trustReference, complete in
            let trust = sec_trust_copy_ref(trustReference).takeRetainedValue()
            let problem = verifier.problem(with: trust)
            let certificate = CertificateVerifier.leafCertificate(of: trust).map { SecCertificateCopyData($0) as Data }
            attempt.update {
                $0.peerCertificate = certificate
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
