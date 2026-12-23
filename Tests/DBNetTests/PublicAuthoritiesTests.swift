import DBCore
@testable import DBNet
import Foundation
import Security
import Testing

/// A certificate of a public authority says nothing without the name of the server, whatever the file is called (SVC-2).
@Suite struct PublicAuthoritiesTests {
    let certificates: TestCertificates
    init() throws { certificates = try TestCertificates.shared.get() }

    private static let bundle = "/etc/ssl/cert.pem"

    private func root(_ name: String) throws -> Data {
        try #require(try PEMCertificates.load(path: Self.bundle).first {
            SecCertificateCreateWithData(nil, $0 as CFData).flatMap { SecCertificateCopySubjectSummary($0) as String? } == name
        })
    }

    /// In a folder that nobody knows.
    private func file(_ name: String, _ all: [Data]) throws -> String {
        let path = certificates.path("\(UUID().uuidString)-\(name)")
        try Data(all.map { "-----BEGIN CERTIFICATE-----\n\($0.base64EncodedString(options: .lineLength64Characters))\n-----END CERTIFICATE-----\n" }.joined().utf8).write(to: URL(filePath: path))
        return path
    }

    private func verifier(_ mode: TLSMode, _ path: String?, host: String = TestCertificates.host) throws -> CertificateVerifier {
        try CertificateVerifier(TLSConfig(mode: mode, caCertificatePath: path), serverName: host)
    }

    private func isRefused(_ path: String?, host: String = TestCertificates.host) -> Bool {
        do { _ = try verifier(.verifyCA, path, host: host) } catch { return error.localizedDescription.contains("only protect with the TLS mode verify-full") }
        return false
    }

    @Test func aCopyOfTheBundleNeedsTheName() throws {
        let all = try PEMCertificates.load(path: Self.bundle), copy = try file("cacert.pem", all)
        #expect(isRefused(copy) && isRefused("/" + Self.bundle) && isRefused("/private" + Self.bundle) && isRefused("/etc/../etc/ssl/cert.pem"))
        // With the name, a public certificate for another one is not enough.
        let public_ = try #require(SecCertificateCreateWithData(nil, try root("ISRG Root X1") as CFData))
        var trust: SecTrust?
        SecTrustCreateWithCertificates(public_, SecPolicyCreateSSL(true, TestCertificates.host as CFString), &trust)
        #expect(try verifier(.verifyFull, copy).problem(with: #require(trust)) != nil)
    }

    @Test func oneOfThemIsEnough() throws {
        let own = try #require(try PEMCertificates.load(path: certificates.authority).first)
        #expect(try isRefused(file("one.pem", [root("ISRG Root X1")])) && isRefused(file("mixed.pem", [own, root("ISRG Root X1")])))
        #expect(!isRefused(certificates.authority) && !isRefused(certificates.path("bundle.pem")))
        #expect(try verifier(.verifyCA, certificates.authority).problem(with: certificates.trust(.wrongHost)) == nil)
    }

    /// An authority that a public one signs signs for everybody too. The one that signs macOS is always at hand.
    @Test func theOnesBelowAPublicAuthorityArePublic() throws {
        var code: SecStaticCode?, information: CFDictionary?
        #expect(SecStaticCodeCreateWithPath(URL(filePath: "/bin/ls") as CFURL, [], &code) == errSecSuccess)
        #expect(SecCodeCopySigningInformation(try #require(code), SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess)
        let chain = try #require((information as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate])
        try #require(chain.count == 3)
        #expect(try PublicAuthorities.include(anyOf: [SecCertificateCopyData(chain[1]) as Data]))
        #expect(try !PublicAuthorities.include(anyOf: PEMCertificates.load(path: certificates.path("middle.pem"))))
    }

    /// Without a file they are the ones of macOS, and the clients of PostgreSQL and MySQL refuse that too.
    @Test func withoutAFileTheNameIsNeeded() throws {
        #expect(isRefused(nil) && isRefused("") && !isRefused(nil, host: TestCertificates.amazonHost))
        #expect(throws: Never.self) { try verifier(.verifyFull, nil) }
    }

    /// It has more than a hundred certificates, and all of them are private.
    @Test func theOnesOfAmazonArePrivate() throws {
        let clock = ContinuousClock(), path = try file("global-bundle.pem", AmazonAuthorities.certificates)
        #expect(!isRefused(path, host: "shop.c7tj4example.us-gov-west-1.rds.amazonaws.com"))
        #expect(clock.measure { _ = isRefused(path) } < .seconds(1))
    }
}
