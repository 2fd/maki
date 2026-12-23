import DBCore
import DBNet
import Foundation
import Testing

/// With programs of macOS, never the ones of a cloud.
@Suite(.timeLimit(.minutes(1))) struct CommandRunnerTests {
    private let runner = CommandRunner()

    private func run(_ path: String, _ arguments: [String], environment: [String: String] = [:], timeout: Duration = .seconds(20)) async throws -> CommandOutput {
        try await runner.run(URL(filePath: path), arguments, environment: environment, timeout: timeout)
    }

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    @Test func givesWhatTheProgramWrites() async throws {
        let result = try await run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"])
        #expect(result.status == 3 && result.output == Data("out\n".utf8) && result.errors == Data("err\n".utf8))
    }

    @Test func argumentsGoAsTheyAre() async throws {
        let arguments = ["$HOME `id`; rm -rf x", "a b", "\"'", "*", "-n"]
        let result = try await run("/usr/bin/printf", ["%s\n"] + arguments)
        #expect(String(decoding: result.output, as: UTF8.self) == arguments.map { $0 + "\n" }.joined())
    }

    @Test func inheritsNothing() async throws {
        setenv("MAKI_TEST_SECRET", "secret", 1)
        defer { unsetenv("MAKI_TEST_SECRET") }
        let result = try await run("/usr/bin/env", [], environment: ["ONLY": "this"])
        #expect(String(decoding: result.output, as: UTF8.self) == "ONLY=this\n")
    }

    @Test func hasNoInput() async throws {
        #expect(try await run("/bin/cat", []).output.isEmpty)
    }

    @Test func readsUntilALimitAndDropsTheRest() async throws {
        let result = try await run("/bin/sh", ["-c", "/usr/bin/yes | /usr/bin/head -c 3000000; echo end >&2"])
        #expect(result.status == 0 && result.output.count == 64 << 10 && result.errors == Data("end\n".utf8))
    }

    @Test func explainsAProgramThatDoesNotStart() async throws {
        await #expect(throws: DBError.authentication("“nothing” could not be started.")) { try await run("/nonexistent/nothing", []) }
    }

    /// `gcloud` is a script that waits for another program.
    @Test(arguments: [true, false]) func stopsTheProgramAndWhatItStarted(isCancelled: Bool) async throws {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let file = URL(filePath: base).appending(path: "dbnet-pids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = "/bin/sleep 60 & echo \"$$ $!\" > \"$OUT\"; wait"
        let task = Task {
            try await run("/bin/sh", ["-c", script], environment: ["OUT": file.path(percentEncoded: false)], timeout: isCancelled ? .seconds(50) : .seconds(1))
        }
        var pids: [pid_t] = []
        while pids.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
            pids = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        }
        if isCancelled { task.cancel() }
        do {
            _ = try await task.value
            Issue.record("it ended")
        } catch {
            #expect(error as? DBError == (isCancelled ? .cancelled : .timeout("“sh” did not finish in time.")))
        }
        let limit = ContinuousClock.now + .seconds(5)
        while pids.contains(where: isAlive), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!pids.contains(where: isAlive))
    }

    /// It would keep the pipes open.
    @Test func doesNotWaitForWhatStaysInTheBackground() async throws {
        let start = ContinuousClock.now
        let result = try await run("/bin/sh", ["-c", "/bin/sleep 8 & echo done"])
        #expect(result.output == Data("done\n".utf8))
        #expect(start.duration(to: .now) < .seconds(6))
    }
}
