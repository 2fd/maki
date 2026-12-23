import CryptoKit
import DBCore
@testable import DBNet
import Foundation
import Security
import Testing

/// PG-3.
@Suite struct AmazonAuthoritiesTests {
    let certificates: TestCertificates
    init() throws { certificates = try TestCertificates.shared.get() }

    private static let publicAuthorities = "nor by an authority that this Mac trusts"

    /// The authority of the tests takes the place of the ones of Amazon.
    private func problem(_ leaf: TestCertificates.Leaf, _ mode: TLSMode, host: String = TestCertificates.amazonHost, file: String? = nil) throws -> DBError? {
        let trust = try certificates.trust(leaf)
        let verifier = try CertificateVerifier(TLSConfig(mode: mode, caCertificatePath: file.map(certificates.path)), serverName: host,
                                               amazonAuthorities: PEMCertificates.load(path: certificates.authority))
        return verifier.problem(with: trust)
    }

    @Test func hasTheFileThatAmazonPublishes() {
        let hash = SHA256.hash(data: Data((AmazonAuthorities.source + "\n").utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(hash == "90a6f1a7978a1b1b096dca6c57511ca48d3b8cf052f8e704baf358f34ea2f21b")
    }

    /// An intermediate one would stay good after Amazon revokes it.
    @Test func hasOnlyRoots() throws {
        let all = AmazonAuthorities.certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        #expect(all.count == AmazonAuthorities.source.components(separatedBy: "BEGIN CERTIFICATE").count - 1)
        #expect(all.count > 100)
        for certificate in all {
            #expect(SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? == SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?)
            #expect((SecCertificateCopySubjectSummary(certificate) as String? ?? "").contains("Amazon RDS"))
        }
    }

    @Test(arguments: [
        ("shop.c7tj4example.us-east-1.rds.amazonaws.com", true), ("SHOP.cluster-ro-c7.eu-west-1.RDS.amazonaws.com", true),
        ("mycluster.cluster-abc123.us-east-1.docdb.amazonaws.com", true), ("us-gov-shop.c7tj4example.us-east-1.rds.amazonaws.com", true),
        // Their authorities are not in the file.
        ("shop.c7tj4example.us-gov-west-1.rds.amazonaws.com", false), ("shop.cluster-c7.US-GOV-EAST-1.rds.amazonaws.com", false),
        ("shop.c7tj4example.cn-north-1.rds.amazonaws.com.cn", false),
        (".rds.amazonaws.com", false), ("rds.amazonaws.com", false),
        ("shop.rds.amazonaws.com.example.com", false), ("evilrds.amazonaws.com", false), ("ec2-1-2-3-4.compute-1.amazonaws.com", false), ("", false),
    ]) func onlyForTheHostsOfAmazon(host: String, isCovered: Bool) {
        #expect(AmazonDatabaseHost.isCovered(host) == isCovered)
    }

    /// What the form says about the file of Amazon has to be true here.
    @Test(arguments: ["us-east-1.rds.amazonaws.com", "sa-east-1.docdb.amazonaws.com", "us-gov-west-1.rds.amazonaws.com", "cn-north-1.rds.amazonaws.com.cn"])
    func theFormAsksForTheFileThatIsNotHere(domain: String) throws {
        let region = try #require(domain.split(separator: ".").first)
        let isHere = AmazonAuthorities.certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            .contains { (SecCertificateCopySubjectSummary($0) as String? ?? "").contains(region) }
        let parsed = try ConnectionStringParser.parse("postgres://ana@shop.c7tj4example.\(domain)/shop?sslmode=verify-ca&sslrootcert=global-bundle.pem")
        #expect(parsed.missing.contains(.caCertificate) == !isHere)
        #expect(parsed.config.tls == (isHere ? TLSConfig(mode: .verifyFull) : TLSConfig(mode: .verifyCA, caCertificatePath: "global-bundle.pem")))
        #expect(parsed.notes.contains { $0.contains("come with the app") } == isHere)
    }

    /// They are private too, so with `verify-ca` the ones of the system would accept anybody.
    @Test(arguments: ["shop.c7tj4example.us-gov-west-1.rds.amazonaws.com", "shop.c7tj4example.cn-north-1.rds.amazonaws.com.cn"])
    func otherRegionsNeedTheirFile(host: String) throws {
        let error = #expect(throws: DBError.self) { try CertificateVerifier(TLSConfig(mode: .verifyCA), serverName: host) }
        #expect(error?.localizedDescription.contains("Choose their CA certificate file") == true)
        #expect(try problem(.valid, .verifyCA, host: host, file: "ca.pem") == nil)
        // RDS Proxy has a public certificate there too.
        #expect(try problem(.valid, .verifyFull, host: host)?.localizedDescription.contains("an authority that this Mac trusts") == true)
    }

    @Test func acceptsTheAuthoritiesOfAmazonForItsHosts() throws {
        #expect(try problem(.amazon, .verifyFull) == nil)
        #expect(try problem(.amazon, .verifyCA) == nil)
        #expect(try problem(.valid, .verifyCA) == nil)
    }

    @Test func stillChecksTheRest() throws {
        #expect(try problem(.valid, .verifyFull)?.localizedDescription.hasPrefix("The server certificate is not valid for “\(TestCertificates.amazonHost)”.") == true)
        #expect(try problem(.expired, .verifyFull)?.localizedDescription == "The server certificate expired on 2025-06-01.")
        #expect(try problem(.clientOnly, .verifyCA)?.localizedDescription == "The server certificate is not meant for servers.")
    }

    @Test func doesNotUseThemForOtherHosts() throws {
        #expect(try problem(.valid, .verifyFull, host: TestCertificates.host)?.localizedDescription.contains("an authority that this Mac trusts") == true)
        #expect(throws: CertificateVerifier.needsName) { try problem(.valid, .verifyCA, host: TestCertificates.host) }
    }

    /// Anybody can get a certificate of a public authority, so with `verify-ca` those do not count.
    @Test func addsTheOnesOfTheSystemOnlyWithTheName() throws {
        let verifier = { (mode: TLSMode) in try CertificateVerifier(TLSConfig(mode: mode), serverName: TestCertificates.amazonHost, amazonAuthorities: []) }
        let strangers = { (mode: TLSMode) throws -> DBError? in
            try CertificateVerifier(TLSConfig(mode: mode), serverName: TestCertificates.amazonHost,
                                    amazonAuthorities: PEMCertificates.load(path: certificates.path("stranger.pem"))).problem(with: certificates.trust(.amazon))
        }
        #expect(try strangers(.verifyFull)?.localizedDescription.contains(Self.publicAuthorities) == true)
        #expect(try strangers(.verifyCA)?.localizedDescription.contains("use the TLS mode verify-full") == true)
        for mode in [TLSMode.verifyCA, .verifyFull] { #expect(try verifier(mode).problem(with: certificates.trust(.amazon)) != nil) }
    }

    /// RDS Proxy. No public authority signs for tests, but one of them is known here, and then only its name is wrong.
    @Test func theOnesOfTheSystemCountAfterTheOnesOfAmazon() throws {
        var anchors: CFArray?, trust: SecTrust?
        try #require(SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess)
        let anchor = try #require((anchors as? [SecCertificate])?.first { SecCertificateCopySubjectSummary($0) as String? == "Amazon Root CA 1" })
        try #require(SecTrustCreateWithCertificates(anchor, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
        let verifier = try CertificateVerifier(TLSConfig(mode: .verifyFull), serverName: TestCertificates.amazonHost)
        let message = verifier.problem(with: try #require(trust))?.localizedDescription ?? ""
        #expect(!message.isEmpty && !message.contains(Self.publicAuthorities), "\(message)")
    }

    @Test func theChosenFileWins() throws {
        #expect(try problem(.amazon, .verifyFull, file: "stranger.pem") == .tls("The server certificate is not signed by the chosen CA certificate."))
        #expect(try problem(.amazon, .verifyFull, file: "ca.pem") == nil)
    }
}
