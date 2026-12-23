import DBCore
import Foundation

/// Passwords that last minutes, made by the official tool of each cloud with the login that the user has there (PG-4, D15).
///
/// The app never sees that login. It runs the tool from a fixed folder and without a shell, and keeps what it answers in memory until shortly
/// before it expires.
public final class CloudLogins: Sendable {
    /// For the whole app, so that the sessions that open at the same time share one password.
    public static let shared = CloudLogins()

    private struct Command: Hashable, Sendable {
        let tool: CloudTool
        let arguments: [String]
    }

    private let runner: any CommandRunning
    private let home: URL
    private let now: @Sendable () -> Date
    private let passwords: TokenCache<Command, String>
    /// Both tools ask servers of their cloud, and may have to renew the login of the user first.
    private static let timeout = Duration.seconds(45)

    /// - Parameters: Only replaced by tests.
    public init(runner: any CommandRunning = CommandRunner(), home: URL = .homeDirectory, now: @escaping @Sendable () -> Date = { .now }) {
        self.runner = runner
        self.home = home
        self.now = now
        passwords = TokenCache(now: now)
    }

    /// Ask for it before connecting, because it can take longer than the server waits. Send it only over the connection that `tls` describes.
    ///
    /// - Parameters:
    ///   - server: Its real name and port, also through a tunnel or with `hostaddr`: AWS signs them.
    ///   - username: Of the database.
    ///   - tls: Of the connection. It must check who the server is, because whoever gets the password can use it.
    public func password(for authentication: Authentication, server: HostPort, username: String?, tls: TLSConfig) async throws -> String {
        let command = try Self.command(for: authentication, server: server, username: username)
        try Self.checkIdentity(of: server, with: tls, for: authentication)
        return try await passwords.token(for: command) { try await self.run(command, server) }
    }

    /// Call it when the server did not accept the password, so that the next one is new.
    public func forget(_ password: String) { passwords.forget { $0 == password } }

    // MARK: Before running

    private static func checkIdentity(of server: HostPort, with tls: TLSConfig, for authentication: Authentication) throws(DBError) {
        if tls.mode == .verifyFull { return }
        // Cloud SQL gives each instance an authority of its own and certificates without the address, so its authority says who it is. The one of
        // RDS is the same for all the databases of a region, also the ones of others.
        if case .googleIAM = authentication, tls.mode == .verifyCA, let path = tls.caCertificatePath, !path.isEmpty,
           path != CertificateVerifier.systemAuthorities { return }
        throw .tls("A login with a cloud account sends a password that works for whoever gets it. Use the TLS mode verify-full"
            + (authentication.isGoogle ? ", or verify-ca with the CA certificate of the instance." : "."))
    }

    private static func command(for authentication: Authentication, server: HostPort, username: String?) throws(DBError) -> Command {
        switch authentication {
        case .awsIAM(let identity):
            guard let region = AmazonHost.region(of: server.host) else {
                throw .authentication("AWS signs the login for the name that the database has in RDS, which ends in “rds.amazonaws.com”. "
                    + "Use that one as the host.")
            }
            guard let username, !username.isEmpty else { throw .authentication("A login with IAM needs the name of the database user.") }
            // `--name=value`, so that no value can be taken for another option.
            var arguments = ["rds", "generate-db-auth-token", "--hostname=\(server.host)", "--port=\(server.port)", "--username=\(username)",
                             "--region=\(identity.region ?? region)"]
            if let profile = identity.profile { arguments.append("--profile=\(profile)") }
            return Command(tool: .aws, arguments: try checked(arguments))
        case .googleIAM(let identity):
            // Not `auth print-access-token`: that one opens the whole cloud account to whoever has the database.
            let account = identity.account.map { ["--account=\($0)"] } ?? []
            return Command(tool: .gcloud, arguments: try checked(["sql", "generate-login-token"] + account))
        case .google:
            throw .unsupported("This login is only for BigQuery.")
        }
    }

    /// `aws` replaces `file://…` by the content of the file, and it would end in a password that travels to the server.
    private static func checked(_ arguments: [String]) throws(DBError) -> [String] {
        for argument in arguments {
            let isPlain = argument.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control }
            guard isPlain, !argument.contains("://"), argument.utf8.count <= 512 else {
                throw .authentication("The user, the profile, the region or the account has characters that are not valid.")
            }
        }
        return arguments
    }

    // MARK: Running

    private func run(_ command: Command, _ server: HostPort) async throws -> (token: String, goodUntil: Date) {
        let tool = command.tool
        guard let executable = tool.executable(home: home) else { throw DBError.authentication(tool.missing) }
        let start = now()
        let result = try await runner.run(executable, command.arguments, environment: tool.environment(for: executable, home: home), timeout: Self.timeout)
        guard result.status == 0 else {
            let reason = ToolMessage.clean(result.errors) ?? "It ended with status \(result.status)."
            throw DBError.authentication("\(tool.name) could not make the password. \(reason)")
        }
        let password = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (20...8192).contains(password.utf8.count), password.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            throw DBError.authentication("\(tool.name) did not answer with a password.")
        }
        switch tool {
        case .aws:
            guard password.lowercased().hasPrefix("\(server.host):\(server.port)/?".lowercased()), password.contains("X-Amz-Signature=") else {
                throw DBError.authentication("\(tool.name) did not answer with a password for \(server).")
            }
            return (password, (AmazonHost.expiration(ofToken: password) ?? start).addingTimeInterval(-120))
        case .gcloud:
            // It lasts up to an hour, and the tool does not say how long.
            return (password, start.addingTimeInterval(30 * 60))
        }
    }
}

private extension Authentication {
    var isGoogle: Bool { if case .googleIAM = self { true } else { false } }
}

enum CloudTool: String, Sendable {
    case aws, gcloud

    var name: String { self == .aws ? "The AWS CLI" : "The Google Cloud CLI" }

    var missing: String {
        switch self {
        case .aws: "The AWS CLI is not installed. Install it with “brew install awscli”, log in with it, and try again."
        case .gcloud: "The Google Cloud CLI is not installed. Install it with “brew install --cask google-cloud-sdk”, log in with it, and try again."
        }
    }

    /// The ones that the installers of Homebrew, MacPorts, Amazon and Google use. `PATH` does not count: others can change it.
    private func folders(home: URL) -> [String] {
        let common = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        switch self {
        case .aws: return common + ["/usr/local/aws-cli", home.appending(path: "aws-cli").path(percentEncoded: false)]
        case .gcloud:
            let folder = "google-cloud-sdk/bin"
            return common + ["/opt/homebrew/share/\(folder)", "/usr/local/share/\(folder)", "/usr/local/\(folder)",
                             home.appending(path: folder).path(percentEncoded: false)]
        }
    }

    func executable(home: URL) -> URL? {
        folders(home: home).map { URL(filePath: $0).appending(path: rawValue) }.first { file in
            var status = stat()
            let path = file.path(percentEncoded: false)
            // One that anybody can change is not the one that the user installed.
            return stat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFREG && status.st_mode & S_IWOTH == 0 && access(path, X_OK) == 0
        }
    }

    /// Nothing of the app goes to the tool. `HOME` is how it finds the login of the user.
    func environment(for executable: URL, home: URL) -> [String: String] {
        let folder = executable.deletingLastPathComponent().path(percentEncoded: false)
        // Python for `gcloud`, and what a profile of `aws` can name to get its credentials.
        let path = [folder, "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        let common = ["HOME": home.path(percentEncoded: false), "USER": NSUserName(), "LOGNAME": NSUserName(), "LANG": "en_US.UTF-8",
                      "PATH": path.joined(separator: ":"), "TMPDIR": NSTemporaryDirectory()]
        let own = switch self {
        // Outside of Amazon, asking the machine for credentials only wastes time.
        case .aws: ["AWS_PAGER": "", "AWS_CLI_AUTO_PROMPT": "off", "AWS_EC2_METADATA_DISABLED": "true"]
        case .gcloud: ["CLOUDSDK_CORE_DISABLE_PROMPTS": "1", "CLOUDSDK_CORE_DISABLE_FILE_LOGGING": "1"]
        }
        return common.merging(own) { $1 }
    }
}

enum AmazonHost {
    /// `<name>.<id>.<region>.rds.amazonaws.com`, or `.com.cn` in China. `nil` for other hosts.
    static func region(of host: String) -> String? {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.allSatisfy({ $0 < 0x80 && (Character(Unicode.Scalar($0)).isLetter || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x2E) }),
              !labels.contains(""), let index = labels.lastIndex(of: "rds"), index >= 2, !labels[0].hasPrefix("-"),
              ["amazonaws.com", "amazonaws.com.cn"].contains(labels[(index + 1)...].joined(separator: ".")) else { return nil }
        return String(labels[index - 1])
    }

    /// `X-Amz-Date` and `X-Amz-Expires`, which are in the password.
    static func expiration(ofToken token: String) -> Date? {
        guard let query = token.firstIndex(of: "?") else { return nil }
        let pairs = token[token.index(after: query)...].split(separator: "&").map { $0.split(separator: "=", maxSplits: 1) }.filter { $0.count == 2 }
        let values = Dictionary(pairs.map { ($0[0], $0[1]) }) { first, _ in first }
        guard let seconds = values["X-Amz-Expires"].flatMap({ Int($0) }), (1...3600).contains(seconds), let text = values["X-Amz-Date"],
              text.count == 16 else { return nil }
        // `20270115T080000Z`
        let time = text.dropFirst(6)
        guard let date = try? Date("\(text.prefix(4))-\(text.dropFirst(4).prefix(2))-\(time.prefix(5)):\(time.dropFirst(5).prefix(2)):\(time.dropFirst(7))",
                                   strategy: .iso8601) else { return nil }
        return date.addingTimeInterval(TimeInterval(seconds))
    }
}

/// What a tool or a service says of a failure, for an error of the app.
enum ToolMessage {
    /// The last lines, without anything that looks like a credential. `nil` when nothing is left.
    static func clean(_ data: Data) -> String? { clean(String(decoding: data.suffix(8192), as: UTF8.self)) }

    static func clean(_ text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { line in
            line.split(separator: " ").map { isSuspicious($0) ? "…" : String($0) }.joined(separator: " ")
        }
        let message = lines.map { ServerText.clean($0, limit: 300) }.filter { !$0.isEmpty }.suffix(3).joined(separator: " ")
        return message.isEmpty ? nil : message
    }

    private static func isSuspicious(_ word: Substring) -> Bool {
        let marks = ["Signature=", "Credential=", "Security-Token", "ya29.", "AKIA", "ASIA", "eyJ", "PRIVATE", "1//"]
        return word.count > 120 || marks.contains { word.contains($0) }
    }
}
