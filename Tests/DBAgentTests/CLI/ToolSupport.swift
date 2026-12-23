import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// How one run of the tool ended.
struct ToolRun {
    var code: Int32
    var output: String
    var errors: String

    /// The standard output as JSON.
    func json() throws -> NSObject { try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? NSObject) }
    func object() throws -> [String: Any] { try #require(try json() as? [String: Any]) }

    struct ReportedError: Decodable { var code: String; var exitCode: Int32; var message: String; var reasons: [String]? }

    /// The error in JSON, which must be the last line.
    func error() throws -> ReportedError {
        struct Document: Decodable { var error: ReportedError }
        let line = try #require(errors.split(separator: "\n").last)
        return try JSONDecoder().decode(Document.self, from: Data(line.utf8)).error
    }
}

/// Runs the tool with files in the place of the standard streams. It does not listen to signals nor open the app unless a test asks for it.
/// `errors` lets a test read the progress while the tool runs.
func runTool(_ arguments: [String], client: AgentClient = .thatMustNotBeUsed, input: String = "", errors: TemporaryFile? = nil,
             change: (inout CommandLineTool.Surroundings) -> Void = { _ in }) async throws -> ToolRun {
    let (standardInput, output, errors) = (try TemporaryFile(input), try TemporaryFile(), try errors ?? TemporaryFile())
    var surroundings = CommandLineTool.Surroundings(client: client, openApp: { Issue.record("The app was opened"); return false },
                                                    standardInput: standardInput.descriptor, standardOutput: output.descriptor,
                                                    standardError: errors.descriptor, isTerminal: false, isStatusTerminal: false, signals: [])
    // Only the tests of the skill have one.
    surroundings.home = URL(filePath: "/dev/null")
    change(&surroundings)
    let code = await CommandLineTool(surroundings).run(arguments)
    // The tool only had the descriptors, which close with their files.
    withExtendedLifetime((standardInput, output, errors)) {}
    return ToolRun(code: code, output: try output.contents(), errors: try errors.contents())
}

/// It disappears with the value, and it is not there until somebody creates it.
final class TemporaryFolder: Sendable {
    let url = URL(filePath: TemporaryFile.folder, directoryHint: .isDirectory).appending(path: "dbq-\(UUID().uuidString)", directoryHint: .isDirectory)
    var path: String { url.path(percentEncoded: false) }
    deinit { try? FileManager.default.removeItem(at: url) }

    func create() -> Self {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return self
    }

    /// `nil` when it does not exist.
    var names: [String]? { try? FileManager.default.contentsOfDirectory(atPath: path).sorted() }
}

final class TemporaryFile: Sendable {
    /// `NSTemporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
    static let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    let path: String
    let descriptor: Int32

    init(_ contents: Data) throws {
        var template = Array((Self.folder as NSString).appendingPathComponent("dbq-XXXXXX").utf8CString)
        descriptor = mkstemp(&template)
        path = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        try #require(descriptor >= 0)
        try FileHandle(fileDescriptor: descriptor).write(contentsOf: contents)
        try #require(lseek(descriptor, 0, SEEK_SET) == 0)
    }
    convenience init(_ text: String = "") throws { try self.init(Data(text.utf8)) }

    deinit {
        close(descriptor)
        unlink(path)
    }

    func contents() throws -> String { String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self) }
}

extension AgentClient {
    static let thatMustNotBeUsed = AgentClient {
        Issue.record("The app was called")
        throw AgentError(.internalError, "The test did not expect a request.")
    }
    static let ofAClosedApp = AgentClient { throw AgentError(.appNotRunning, "It is not running.") }

    /// Answers like the app until the requester leaves. What comes then was on its way.
    /// - Parameter closes: false for an app that hangs.
    static func ofAnApp(says messages: [ServerMessage], onceItLeaves late: [ServerMessage], closes: Bool = true, farewell: Duration = .seconds(5)) -> AgentClient {
        AgentClient(farewell: farewell) {
            let (near, far) = connectedPair()
            _ = Task {
                let channel = FrameChannel(owning: far)
                _ = try await channel.receive()
                try await channel.send(try WireCoding.encode(ServerMessage.hello(version: wireVersion)))
                _ = try await channel.receive()
                for message in messages { try await channel.send(try WireCoding.encode(message)) }
                await channel.waitForEnd()
                for message in late { try await channel.send(try WireCoding.encode(message)) }
                if !closes { try await Task.sleep(for: .seconds(20)) }
            }
            return near
        }
    }
}
