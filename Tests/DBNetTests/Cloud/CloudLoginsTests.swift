import DBCore
@testable import DBNet
import Foundation
import Synchronization
import Testing

/// Never runs anything.
private final class FakeRunner: CommandRunning {
    struct Call: Sendable { let executable: String, arguments: [String], environment: [String: String] }
    private let made = Mutex<[Call]>([])
    private let answer: @Sendable (Int, [String]) async throws -> CommandOutput
    var calls: [Call] { made.withLock { $0 } }

    init(_ answer: @escaping @Sendable (Int, [String]) async throws -> CommandOutput) { self.answer = answer }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration) async throws -> CommandOutput {
        let number = made.withLock { $0.append(Call(executable: executable.path(percentEncoded: false), arguments: arguments, environment: environment)); return $0.count }
        return try await answer(number, arguments)
    }
}

private let server = HostPort(host: "shop.c7tj4example.us-east-1.rds.amazonaws.com", port: 5432)
private let verified = TLSConfig(mode: .verifyFull)

/// PG-4 and D15. The tools that this suite finds are never run, and where they are not installed it puts others in a home of its own.
@Suite(.timeLimit(.minutes(1))) final class CloudLoginsTests {
    private let home: URL
    private let clock = TestClock()

    init() throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        home = URL(filePath: base, directoryHint: .isDirectory).appending(path: "dbnet-home-\(UUID().uuidString)")
        for tool in ["google-cloud-sdk/bin/gcloud", "aws-cli/aws"].map({ home.appending(path: $0) }) {
            try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/usr/bin/false\n".utf8).write(to: tool)
            #expect(chmod(tool.path(percentEncoded: false), 0o755) == 0)
        }
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    private func logins(_ runner: FakeRunner) -> CloudLogins { CloudLogins(runner: runner, home: home) { [clock] in clock.now } }

    private static func token(_ number: Int = 1, date: String = "20270115T080000Z") -> CommandOutput {
        CommandOutput(status: 0, output: Data(("\(server.host):5432/?Action=connect&DBUser=ana&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=\(date)"
            + "&X-Amz-Expires=900&X-Amz-SignedHeaders=host&X-Amz-Signature=0123abcd\(number)\n").utf8))
    }

    private static let google = Authentication.googleIAM(GoogleIdentity())

    private func failure(_ operation: () async throws -> String) async -> String? {
        do { _ = try await operation() } catch { return (error as? DBError)?.localizedDescription }
        return nil
    }

    // MARK: AWS

    @Test func asksTheToolOfAmazon() async throws {
        let runner = FakeRunner { number, _ in Self.token(number) }
        let identity = AWSIdentity(profile: "my profile", region: nil)
        let password = try await logins(runner).password(for: .awsIAM(identity), server: server, username: "ana", tls: verified)
        #expect(password.hasPrefix("\(server.host):5432/?Action=connect") && password.hasSuffix("0123abcd1"))
        let call = try #require(runner.calls.first)
        #expect(call.executable.hasPrefix("/") && call.executable.hasSuffix("/aws"))
        #expect(call.arguments == ["rds", "generate-db-auth-token", "--hostname=\(server.host)", "--port=5432", "--username=ana", "--region=us-east-1",
                                   "--profile=my profile"])
    }

    @Test func sharesAPasswordUntilShortlyBeforeItEnds() async throws {
        clock.advance(by: Self.start.timeIntervalSince(clock.now))
        let runner = FakeRunner { number, _ in
            try await Task.sleep(for: .milliseconds(50))
            return Self.token(number)
        }
        let logins = logins(runner), ask = { @Sendable in try await logins.password(for: .awsIAM(AWSIdentity()), server: server, username: "ana", tls: verified) }
        let many = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<10 { group.addTask { try await ask() } }
            return try await group.reduce(into: Set()) { $0.insert($1) }
        }
        #expect(many.count == 1 && runner.calls.count == 1)
        clock.advance(by: 779)
        #expect(try await ask() == many.first)
        clock.advance(by: 2)
        let second = try await ask()
        #expect(second != many.first && runner.calls.count == 2)
        logins.forget(second)
        #expect(try await ask() != second)
    }

    private static let start = try! Date("2027-01-15T08:00:00Z", strategy: .iso8601)

    @Test func readsHowLongAPasswordLasts() {
        #expect(AmazonHost.expiration(ofToken: "h/?X-Amz-Date=20270115T080000Z&X-Amz-Expires=900&X=1") == Self.start.addingTimeInterval(900))
        for bad in ["", "h?X-Amz-Date=20270115T080000Z", "h?X-Amz-Date=yesterday&X-Amz-Expires=900", "h?X-Amz-Date=20270115T080000Z&X-Amz-Expires=99999999999999999999",
                    "h?X-Amz-Date=2027\u{301}0115T08000Z&X-Amz-Expires=900"] {
            #expect(AmazonHost.expiration(ofToken: bad) == nil)
        }
    }

    @Test(arguments: [
        (server.host, "us-east-1"), ("SHOP.cluster-ro-c7.eu-west-1.RDS.amazonaws.com", "eu-west-1"), ("a.b.cn-north-1.rds.amazonaws.com.cn", "cn-north-1"),
        ("db.example.com", nil), ("shop.us-east-1.rds.amazonaws.com.evil.com", nil), ("rds.amazonaws.com", nil), ("10.0.0.1", nil), ("", nil),
        ("a b.c.us-east-1.rds.amazonaws.com", nil), ("--x.c.us-east-1.rds.amazonaws.com", nil), ("a..us-east-1.rds.amazonaws.com", nil),
        ("\u{430}.c.us-east-1.rds.amazonaws.com", nil), ("a/?.c.us-east-1.rds.amazonaws.com", nil),
    ]) func onlySignsForTheNamesOfRDS(host: String, region: String?) {
        #expect(AmazonHost.region(of: host) == region)
    }

    /// `aws` would read the file and put it in the password.
    @Test(arguments: ["file:///etc/passwd", "fileb://x", "https://example.com/x", "a\nb", "a\u{0}b"]) func valuesAreNeverReadAsFiles(value: String) async {
        let runner = FakeRunner { number, _ in Self.token(number) }
        for (identity, user) in [(AWSIdentity(), value), (AWSIdentity(profile: value), "ana"), (AWSIdentity(region: value), "ana")] {
            #expect(await failure { try await logins(runner).password(for: .awsIAM(identity), server: server, username: user, tls: verified) }
                == "The user, the profile, the region or the account has characters that are not valid.")
        }
        #expect(await failure { try await logins(runner).password(for: .googleIAM(GoogleIdentity(account: value)), server: server, username: nil, tls: verified) } != nil)
        #expect(runner.calls.isEmpty)
    }

    @Test(arguments: ["", "x\n", "usage: aws [options]\n", "other.example.com:5432/?Action=connect&X-Amz-Signature=1",
                                            String(repeating: "x", count: 10_000)])
    func doesNotSendWhatIsNotAPassword(output: String) async {
        let runner = FakeRunner { _, _ in CommandOutput(status: 0, output: Data(output.utf8)) }
        let message = await failure { try await logins(runner).password(for: .awsIAM(AWSIdentity()), server: server, username: "ana", tls: verified) }
        #expect(message?.hasPrefix("The AWS CLI did not answer with a password") == true)
    }

    // MARK: Google

    @Test func asksTheToolOfGoogleForATokenThatOnlyOpensDatabases() async throws {
        let runner = FakeRunner { number, _ in CommandOutput(status: 0, output: Data("ya29.fake-token-of-login-\(number)\n".utf8)) }
        let logins = logins(runner), ask = { (account: String?) in
            try await logins.password(for: .googleIAM(GoogleIdentity(account: account)), server: HostPort(host: "10.0.0.5", port: 5432), username: "ana", tls: verified)
        }
        #expect(try await ask(nil) == "ya29.fake-token-of-login-1")
        #expect(try await ask("ana@acme.io") == "ya29.fake-token-of-login-2")
        #expect(runner.calls.map(\.arguments) == [["sql", "generate-login-token"], ["sql", "generate-login-token", "--account=ana@acme.io"]])
        clock.advance(by: 29 * 60)
        #expect(try await ask(nil) == "ya29.fake-token-of-login-1")
        clock.advance(by: 61)
        #expect(try await ask(nil) == "ya29.fake-token-of-login-3")
    }

    @Test func givesTheToolAlmostNothing() async throws {
        setenv("MAKI_TEST_SECRET", "secret", 1)
        defer { unsetenv("MAKI_TEST_SECRET") }
        let runner = FakeRunner { _, _ in CommandOutput(status: 0, output: Data("ya29.fake-token-of-login".utf8)) }
        _ = try await logins(runner).password(for: Self.google, server: server, username: nil, tls: verified)
        let environment = try #require(runner.calls.first).environment
        #expect(Set(environment.keys) == ["HOME", "USER", "LOGNAME", "LANG", "PATH", "TMPDIR", "CLOUDSDK_CORE_DISABLE_PROMPTS", "CLOUDSDK_CORE_DISABLE_FILE_LOGGING"])
        #expect(environment["HOME"] == home.path(percentEncoded: false))
        #expect(environment["PATH"]?.split(separator: ":").allSatisfy { $0.hasPrefix("/") } == true)
    }

    @Test func explainsWhyTheToolFailed() async {
        let runner = FakeRunner { number, _ in
            CommandOutput(status: 1, errors: Data(number == 1 ? "\u{1B}[31mERROR:\u{1B}[0m Reauthentication failed.\nPlease run:\n\n  $ gcloud auth login\n".utf8
                : "debug ya29.secret-token AKIAIOSFODNN7SECRET X-Amz-Signature=secret\n".utf8))
        }
        let logins = logins(runner), ask = { try await logins.password(for: Self.google, server: server, username: nil, tls: verified) }
        #expect(await failure(ask) == "The Google Cloud CLI could not make the password. [31mERROR: [0m Reauthentication failed. Please run: $ gcloud auth login")
        // Errors are not kept, and credentials are not shown.
        let second = await failure(ask)
        #expect(second?.contains("debug") == true && second?.lowercased().contains("secret") == false)
    }

    @Test func explainsAToolThatIsNotThere() async {
        let runner = FakeRunner { _, _ in CommandOutput(status: 0) }
        let logins = CloudLogins(runner: runner, home: URL(filePath: "/nonexistent"))
        let message = await failure { try await logins.password(for: Self.google, server: server, username: nil, tls: verified) }
        // Unless this Mac has it in a common folder.
        if CloudTool.gcloud.executable(home: URL(filePath: "/nonexistent")) == nil { #expect(message?.hasPrefix("The Google Cloud CLI is not installed.") == true) }
    }

    @Test func doesNotRunAToolThatAnybodyCanChange() throws {
        let tool = home.appending(path: "google-cloud-sdk/bin/gcloud").path(percentEncoded: false)
        guard CloudTool.gcloud.executable(home: URL(filePath: "/nonexistent")) == nil else { return }
        #expect(CloudTool.gcloud.executable(home: home) != nil)
        for permissions in [0o777, 0o644] {
            #expect(chmod(tool, mode_t(permissions)) == 0)
            #expect(CloudTool.gcloud.executable(home: home) == nil)
        }
    }

    // MARK: TLS

    @Test func needsToKnowWhoTheServerIs() async {
        let runner = FakeRunner { _, _ in CommandOutput(status: 0, output: Data("ya29.fake-token-of-login".utf8)) }
        let aws = Authentication.awsIAM(AWSIdentity())
        let weak = [TLSMode.disable, .prefer, .require, .verifyCA].map { TLSConfig(mode: $0) } + [TLSConfig(mode: .verifyCA, caCertificatePath: "system")]
        for authentication in [aws, Self.google] {
            for tls in weak {
                #expect(await failure { try await logins(runner).password(for: authentication, server: server, username: "ana", tls: tls) }?.contains("verify-full") == true)
            }
        }
        // The authority of RDS signs for everybody's databases, and the one of Cloud SQL for one instance.
        let authority = TLSConfig(mode: .verifyCA, caCertificatePath: "/tmp/server-ca.pem")
        #expect(await failure { try await logins(runner).password(for: aws, server: server, username: "ana", tls: authority) }?.contains("verify-full") == true)
        #expect(runner.calls.isEmpty)
        #expect(await failure { try await logins(runner).password(for: Self.google, server: server, username: "ana", tls: authority) } == nil)
        // A file that is not checked in this mode proves nothing.
        #expect(await failure {
            try await logins(runner).password(for: Self.google, server: server, username: "ana", tls: TLSConfig(mode: .require, caCertificatePath: "/tmp/server-ca.pem"))
        } != nil)
    }
}
