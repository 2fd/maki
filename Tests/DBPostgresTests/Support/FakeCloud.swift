import DBCore
import DBNet
import Foundation
import Synchronization

/// The CLI of a cloud. Nothing runs: the test says what each call answers.
final class FakeCloud: CommandRunning {
    private let folder: TemporaryFolder
    private let made = Mutex<[[String]]>([])
    private let answer: @Sendable (Int) async throws -> CommandOutput
    /// The arguments of each call.
    var calls: [[String]] { made.withLock { $0 } }

    /// - Parameter answer: Gets the number of the call, from 1.
    init(_ answer: @escaping @Sendable (Int) async throws -> CommandOutput) throws {
        folder = try TemporaryFolder()
        self.answer = answer
        // `CloudLogins` looks for the programs before it runs them.
        for tool in ["google-cloud-sdk/bin/gcloud", "aws-cli/aws"] { try folder.write(tool, Data("#!/usr/bin/false\n".utf8), isExecutable: true) }
    }

    var logins: CloudLogins { CloudLogins(runner: self, home: URL(filePath: folder.path)) }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: Duration) async throws -> CommandOutput {
        try await answer(made.withLock { $0.append(arguments); return $0.count })
    }

    /// What `aws rds generate-db-auth-token` prints.
    static func amazonToken(_ server: HostPort, _ number: Int = 1) -> String {
        "\(server)/?Action=connect&DBUser=ana&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=20990115T080000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host"
            + "&X-Amz-Security-Token=\(String(repeating: "FwoGZXIvYXdzE%2F", count: 80))&X-Amz-Signature=0123abcd\(number)"
    }

    static func output(_ text: String) -> CommandOutput { CommandOutput(status: 0, output: Data((text + "\n").utf8)) }
}
