import DBCore
import DBNet
import Foundation
import Testing

private let host = TestCertificates.host

/// `SSLRequest` of PostgreSQL: the server answers one byte.
struct PostgresLikePrelude: StartTLSPrelude {
    let initialBytes = Data([0, 0, 0, 8, 4, 210, 22, 47])
    mutating func consume(_ received: inout Data) -> StartTLSStep {
        switch received.removeFirst() {
        case UInt8(ascii: "S"): .upgrade(sending: Data(), captured: Data())
        case UInt8(ascii: "N"): .refused
        default: .failed("Unexpected answer to the TLS request.")
        }
    }
}

/// MySQL: the server greets first and the client answers with its TLS request.
private struct MySQLLikePrelude: StartTLSPrelude {
    static let greeting = Data("5.7 greeting\n".utf8), request = Data("tls please".utf8)
    let initialBytes = Data()
    mutating func consume(_ received: inout Data) -> StartTLSStep {
        guard let end = received.firstIndex(of: 0x0A) else { return .needMore }
        let greeting = received[...end]
        received.removeSubrange(...end)
        return .upgrade(sending: Self.request, captured: Data(greeting))
    }
}

/// Two round trips.
private struct ChattyPrelude: StartTLSPrelude {
    var saidHello = false
    let initialBytes = Data()
    mutating func consume(_ received: inout Data) -> StartTLSStep {
        guard received.count >= 2 else { return .needMore }
        received.removeFirst(2)
        defer { saidHello = true }
        return saidHello ? .upgrade(sending: Data(), captured: Data()) : .send(Data("hello".utf8))
    }
}

private func roundTrip(_ stream: ByteStream, _ text: String = "ping") async throws -> String {
    try await stream.write(Data(text.utf8))
    return String(decoding: try await stream.read(exactly: text.utf8.count), as: UTF8.self)
}

private func failure(_ operation: () async throws -> Any) async -> DBError? {
    do { _ = try await operation() } catch { return error as? DBError }
    return nil
}

@Suite(.timeLimit(.minutes(1))) struct TLSTests {
    let certificates: TestCertificates
    init() throws { certificates = try TestCertificates.shared.get() }

    private func server(_ leaf: TestCertificates.Leaf = .valid, prelude: TestServer.Prelude? = nil) async throws -> TestServer {
        try await TestServer(identity: certificates.identity(leaf), prelude: prelude) { peer, _ in try await peer.echo() }
    }

    private func connect(_ server: TestServer, _ mode: TLSMode, authority: String? = nil, name: String = host,
                         prelude: (any StartTLSPrelude)? = nil) async throws -> ByteStream {
        try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: mode, caCertificatePath: authority), tlsServerName: name,
                                     prelude: prelude, timeout: .seconds(10))
    }

    @Test(arguments: [TLSMode.prefer, .require]) func encryptsWithoutVerifying(mode: TLSMode) async throws {
        let server = try await server()
        let stream = try await connect(server, mode)
        #expect(stream.isEncrypted)
        #expect(stream.preludeData == nil)
        #expect(stream.peerCertificateSHA256?.count == 32)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test func disableStaysInPlaintext() async throws {
        let server = try await TestServer { peer, _ in try await peer.echo() }
        let stream = try await connect(server, .disable, prelude: PostgresLikePrelude())
        #expect(!stream.isEncrypted)
        #expect(stream.peerCertificateSHA256 == nil)
        #expect(try await roundTrip(stream) == "ping")
    }

    // MARK: Verification

    @Test(arguments: [host, "a.cluster.example.com", "DB.EXAMPLE.COM.", "127.0.0.1"])
    func verifyFullAcceptsTheNamesOfTheCertificate(name: String) async throws {
        let server = try await server()
        let stream = try await connect(server, .verifyFull, authority: certificates.authority, name: name)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test(arguments: ["db.example.org", "example.com", "a.b.cluster.example.com", "cluster.example.com", "10.0.0.1"])
    func verifyFullRejectsOtherNames(name: String) async throws {
        let server = try await server()
        let error = await failure { try await connect(server, .verifyFull, authority: certificates.authority, name: name) }
        guard case .tls(let message) = error else { return #expect(Bool(false), "\(String(describing: error))") }
        #expect(message.hasPrefix("The server certificate is not valid for “\(name)”. It is for db.example.com"))
    }

    @Test func verifyCAIgnoresTheName() async throws {
        let server = try await server(.wrongHost)
        let stream = try await connect(server, .verifyCA, authority: certificates.authority)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test(arguments: [TestCertificates.Leaf.tenYears, .commonNameOnly])
    func customAuthorityFollowsDatabaseConventions(leaf: TestCertificates.Leaf) async throws {
        let server = try await server(leaf)
        let stream = try await connect(server, .verifyFull, authority: certificates.path("bundle.pem"))
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test func acceptsASelfSignedCertificateGivenAsAuthority() async throws {
        let server = try await TestServer(identity: certificates.identity(named: "selfSigned")) { peer, _ in try await peer.echo() }
        let stream = try await connect(server, .verifyFull, authority: certificates.path("selfSigned.pem"))
        #expect(try await roundTrip(stream) == "ping")
    }

    /// As made with `openssl req -x509 -subj /CN=10.0.0.5` for a server that is reached by its address.
    @Test func acceptsAnAddressAsCommonName() async throws {
        let server = try await TestServer(identity: certificates.identity(named: "selfSignedAddress")) { peer, _ in try await peer.echo() }
        let authority = certificates.path("selfSignedAddress.pem")
        let stream = try await connect(server, .verifyFull, authority: authority, name: "127.0.0.1")
        #expect(try await roundTrip(stream) == "ping")
        for name in ["127.0.0.2", host] {
            #expect(await failure { try await connect(server, .verifyFull, authority: authority, name: name) }
                == .tls("The server certificate is not valid for “\(name)”. It is for 127.0.0.1."))
        }
    }

    @Test(arguments: [
        (TestCertificates.Leaf.expired, "ca.pem", "The server certificate expired on 2025-06-01."),
        (.valid, "stranger.pem", "The server certificate is not signed by the chosen CA certificate."),
        (.clientOnly, "ca.pem", "The server certificate is not meant for servers."),
    ])
    func explainsRejectedCertificates(leaf: TestCertificates.Leaf, authority: String, message: String) async throws {
        let server = try await server(leaf)
        for mode in [TLSMode.verifyCA, .verifyFull] {
            #expect(await failure { try await connect(server, mode, authority: certificates.path(authority)) } == .tls(message))
        }
    }

    @Test func systemAuthoritiesRejectAPrivateOne() async throws {
        let server = try await server()
        let error = await failure { try await connect(server, .verifyFull) }
        #expect(error == .tls("The server certificate is not signed by an authority that this Mac trusts. Choose its CA certificate file."))
    }

    @Test func verificationIsNotSkippedAfterALooserConnection() async throws {
        let server = try await server()
        for _ in 0..<3 { _ = try await roundTrip(connect(server, .require)) }
        #expect(await failure { try await connect(server, .verifyFull, authority: certificates.path("stranger.pem")) } != nil)
    }

    @Test func rejectsUnusableAuthorityFiles() async throws {
        let server = try await server()
        let empty = certificates.path("ca.cnf")
        #expect(await failure { try await connect(server, .verifyCA, authority: empty) } == .tls("The file “ca.cnf” has no valid PEM certificates."))
        #expect(await failure { try await connect(server, .verifyCA, authority: "/nonexistent/x.pem") }
            == .tls("The CA certificate file “x.pem” could not be read."))
        #expect(await failure { try await connect(server, .verifyCA, authority: "/dev/zero") }
            == .tls("The CA certificate file “zero” could not be read."))
        #expect(await failure { try await connect(server, .verifyFull, name: "") } != nil)
        #expect(server.connectionCount == 0)
    }

    @Test func theAuthoritiesOfTheSystemNeedTheName() async throws {
        let server = try await server()
        let refusal = DBError.tls("The CA certificates of the system only protect with the TLS mode verify-full. For verify-ca, choose the CA certificate of the server.")
        for mode in [TLSMode.disable, .prefer, .require, .verifyCA] { #expect(await failure { try await connect(server, mode, authority: "system") } == refusal) }
        // The same ones, by the path of their file on a Mac, or because there is no other.
        for path in ["/etc/ssl/cert.pem", nil] { #expect(await failure { try await connect(server, .verifyCA, authority: path) } == refusal) }
        #expect(server.connectionCount == 0)
        #expect(await failure { try await connect(server, .verifyFull, authority: "system") }
            == .tls("The server certificate is not signed by an authority that this Mac trusts. Choose its CA certificate file."))
    }

    // MARK: Without negotiation

    private func direct(_ server: TestServer, _ mode: TLSMode = .verifyFull) async throws -> ByteStream {
        try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: mode, caCertificatePath: certificates.authority), tlsServerName: host,
                                     applicationProtocol: "postgresql", timeout: .seconds(10))
    }

    @Test func startsWithTLSWhenTheServerSpeaksTheProtocol() async throws {
        let server = try await TestServer(identity: certificates.identity(.valid), applicationProtocols: ["h2", "postgresql"]) { peer, _ in try await peer.echo() }
        for mode in [TLSMode.require, .verifyCA, .verifyFull] { #expect(try await roundTrip(direct(server, mode)) == "ping") }
    }

    @Test func refusesAServerThatDoesNotSayTheProtocol() async throws {
        let server = try await server()
        #expect(await failure { try await direct(server) } == .tls("The server at \(server.endpoint) does not accept TLS right away for this protocol. "
            + "Use the normal negotiation."))
        let other = try await TestServer(identity: certificates.identity(.valid), applicationProtocols: ["h2"]) { peer, _ in try await peer.echo() }
        guard case .tls = await failure({ try await direct(other) }) else { return #expect(Bool(false)) }
    }

    @Test func startingWithTLSNeverFallsBack() async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send("E")
        }
        for mode in [TLSMode.disable, .prefer] {
            #expect(await failure { try await direct(server, mode) } == .tls("Starting with TLS right away needs the TLS mode require or a stricter one."))
        }
        #expect(server.connectionCount == 0)
        #expect(await failure { try await direct(server, .require) } == .tls("The server at \(server.endpoint) does not support TLS."))
        #expect(server.connectionCount == 1)
    }

    // MARK: STARTTLS

    @Test func upgradesAfterAPreludeStartedByTheClient() async throws {
        let server = try await server(prelude: .init(requestLength: 8, reply: Data("S".utf8)))
        let stream = try await connect(server, .verifyFull, authority: certificates.authority, prelude: PostgresLikePrelude())
        #expect(stream.isEncrypted)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test func handsTheGreetingOverAfterAPreludeStartedByTheServer() async throws {
        let server = try await server(prelude: .init(greeting: MySQLLikePrelude.greeting, requestLength: MySQLLikePrelude.request.count))
        let stream = try await connect(server, .require, prelude: MySQLLikePrelude())
        #expect(stream.preludeData == MySQLLikePrelude.greeting)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test func supportsSeveralRoundTrips() async throws {
        let server = try await server(prelude: .init(greeting: Data("hi".utf8), requestLength: 5, reply: Data("ok".utf8)))
        #expect(try await roundTrip(connect(server, .require, prelude: ChattyPrelude())) == "ping")
    }

    @Test func rejectsPlaintextInjectedAfterTheUpgrade() async throws {
        let server = try await server(prelude: .init(requestLength: 8, reply: Data("Sevil".utf8)))
        for mode in [TLSMode.prefer, .require] {
            let error = await failure { try await connect(server, mode, prelude: PostgresLikePrelude()) }
            #expect(error == .tls("The server sent unencrypted data after agreeing to use TLS. The connection may be under attack."))
        }
        #expect(server.connectionCount == 2)
    }

    @Test func rejectsPlaintextInjectedWhileTLSStarts() async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive(atLeast: 8)
            try await peer.send("S")
            _ = try await peer.receive()
            try await peer.send("evil")
        }
        #expect(await failure { try await connect(server, .prefer, prelude: PostgresLikePrelude()) }
            == .tls("The server sent unencrypted data after agreeing to use TLS. The connection may be under attack."))
        #expect(server.connectionCount == 1)
    }

    @Test func reportsAFailedPrelude() async throws {
        let server = try await server(prelude: .init(requestLength: 8, reply: Data("E".utf8)))
        #expect(await failure { try await connect(server, .prefer, prelude: PostgresLikePrelude()) }
            == .connection("Unexpected answer to the TLS request."))
    }

    @Test(arguments: [true, false]) func streamsLargeResultsThroughTLS(usesPrelude: Bool) async throws {
        let chunk = Data((0..<1_000_003).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let count = 100
        let prelude = usesPrelude ? TestServer.Prelude(requestLength: 8, reply: Data("S".utf8)) : nil
        let server = try await TestServer(identity: certificates.identity(.valid), prelude: prelude) { peer, _ in
            var remaining = 3 * chunk.count
            while remaining > 0 { remaining -= try await peer.receive().count }
            for _ in 0..<count { try await peer.send(chunk) }
        }
        let stream = try await connect(server, .require, prelude: usesPrelude ? PostgresLikePrelude() : nil)
        for _ in 0..<3 { try await stream.write(chunk) }
        for _ in 0..<count {
            guard try await stream.read(exactly: chunk.count) == chunk else { throw TestFailure("corrupt data") }
        }
    }

    @Test func boundsThePrelude() async throws {
        let server = try await TestServer { peer, _ in try await peer.send(Data(count: 1 << 20)) }
        #expect(await failure { try await connect(server, .prefer, prelude: MySQLLikePrelude()) }
            == .protocolViolation("The server sent too much data before TLS."))
    }

    @Test func noticesAServerThatHangsUpDuringThePrelude() async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive()
            peer.close()
        }
        let clock = ContinuousClock.now
        #expect(await failure { try await connect(server, .require, prelude: PostgresLikePrelude()) } == .connection("The server closed the connection."))
        #expect(clock.duration(to: .now) < .seconds(5))
    }

    // MARK: Fallback

    @Test func preferReconnectsInPlaintextAfterARefusal() async throws {
        let server = try await TestServer { peer, index in
            if index == 0 {
                _ = try await peer.receive(atLeast: 8)
                try await peer.send("N")
            } else {
                try await peer.echo()
            }
        }
        let stream = try await connect(server, .prefer, prelude: PostgresLikePrelude())
        #expect(!stream.isEncrypted)
        #expect(try await roundTrip(stream) == "ping")
        #expect(server.connectionCount == 2)
    }

    @Test(arguments: [TLSMode.require, .verifyCA, .verifyFull]) func strictModesDoNotFallBack(mode: TLSMode) async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive(atLeast: 8)
            try await peer.send("N")
        }
        for prelude in [PostgresLikePrelude(), nil] {
            #expect(await failure { try await connect(server, mode, authority: certificates.authority, prelude: prelude) }
                == .tls("The server at \(server.endpoint) does not support TLS."))
        }
        #expect(server.connectionCount == 2)
    }

    enum PlaintextServer: CaseIterable { case answersText, closes, resets, staysSilent }

    @Test(arguments: PlaintextServer.allCases) func preferRecognizesServersWithoutTLS(kind: PlaintextServer) async throws {
        let server = try await TestServer { peer, index in
            guard index == 0 else { return try await peer.echo() }
            _ = try await peer.receive()
            switch kind {
            case .answersText: try await peer.send("-ERR unknown command\r\n")
            case .closes: peer.close()
            case .resets: peer.reset()
            case .staysSilent: break
            }
        }
        let stream = try await connect(server, .prefer)
        #expect(!stream.isEncrypted)
        #expect(try await roundTrip(stream) == "ping")
    }

    @Test func preferDoesNotFallBackOnTLSAlerts() async throws {
        let server = try await TestServer { peer, _ in
            _ = try await peer.receive()
            try await peer.send(Data([21, 3, 3, 0, 2, 2, 40]))  // fatal handshake_failure
        }
        guard case .tls = await failure({ try await connect(server, .prefer) }) else { return #expect(Bool(false)) }
        #expect(server.connectionCount == 1)
    }

    @Test func timesOutWhenTheHandshakeStalls() async throws {
        let server = try await TestServer { _, _ in }
        let error = await failure {
            try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .require), tlsServerName: host, timeout: .milliseconds(300))
        }
        #expect(error == .timeout("\(server.endpoint) accepted the connection but did not complete the TLS handshake in time."))
    }
}
