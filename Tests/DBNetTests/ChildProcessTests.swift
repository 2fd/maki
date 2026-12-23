import Darwin
import DBCore
import Foundation
import Testing
@testable import DBNet

/// A process that would run for a minute.
private func startSleeping() throws -> Process {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sleep")
    process.arguments = ["60"]
    try process.run()
    return process
}

@Suite(.timeLimit(.minutes(1))) struct ChildProcessTests {
    @Test func diesWithAProcessThatIsKilled() async throws {
        let result = await #expect(processExitsWith: .signal(SIGKILL), observing: [\.standardOutputContent]) {
            let child = try ChildProcess(executable: URL(filePath: "/bin/sh"), arguments: ["-c", "echo pid $$ >&2; exec sleep 60"])
            while !child.failureMessage("", "").contains("pid") { try await Task.sleep(for: .milliseconds(10)) }
            let words = child.failureMessage("", "").split(separator: " ")
            try FileHandle.standardOutput.write(contentsOf: Data("child=\(words.last ?? "");".utf8))
            kill(getpid(), SIGKILL)
            // The signal may arrive after the call returned.
            try await Task.sleep(for: .seconds(30))
        }
        let output = String(decoding: try #require(result).standardOutputContent, as: UTF8.self)
        let pid = try #require(output.firstMatch(of: /child=(\d+);/).flatMap { pid_t($0.1) })
        #expect(try await hasExited(pid))
    }

    /// The `PATH` of an app started from Finder.
    @Test func findsProgramsOutsideTheSystemFolders() async {
        await #expect(processExitsWith: .success) {
            setenv("PATH", "/usr/bin:/bin:/usr/sbin:/sbin", 1)
            let child = try ChildProcess(executable: URL(filePath: "/bin/sh"), arguments: ["-c", "echo \"$PATH\" >&2"])
            await child.waitForOutput()
            #expect(child.failureMessage("", "").contains("/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin"))
        }
    }

    // MARK: Guardian

    @Test func theGuardianStopsWhatItWatches() async throws {
        let process = try startSleeping()
        var guardian: ProcessGuardian? = try ProcessGuardian()
        guardian?.watch(process.processIdentifier)
        let shell = try #require(guardian?.processIdentifier)
        // A child that gets every open file of this process must not keep the pipe open.
        var other = pid_t()
        var arguments = [strdup("sleep"), strdup("60"), nil]
        defer { arguments.forEach { free($0) } }
        try #require(posix_spawn(&other, "/bin/sleep", nil, nil, &arguments, nil) == 0)
        defer {
            kill(other, SIGKILL)
            waitpid(other, nil, 0)
        }
        guardian = nil
        #expect(try await hasExited(process.processIdentifier))
        #expect(try await hasExited(shell))
    }

    /// The number of a process that ended can belong to another one.
    @Test func aDismissedGuardianStopsNothing() async throws {
        let process = try startSleeping()
        defer { process.terminate() }
        for watchesFirst in [true, false] {
            let guardian = try ProcessGuardian()
            if watchesFirst { guardian.watch(process.processIdentifier) }
            guardian.dismiss()
            guardian.dismiss()
            guardian.watch(process.processIdentifier)
            #expect(try await hasExited(guardian.processIdentifier))
        }
        #expect(process.isRunning)
    }

    @Test func survivesTheEndOfTheGuardian() async {
        await #expect(processExitsWith: .success) {
            signal(SIGPIPE, SIG_DFL)
            let guardian = try ProcessGuardian()
            guardian.watch(getpid())
            kill(guardian.processIdentifier, SIGKILL)
            #expect(try await hasExited(guardian.processIdentifier))
            guardian.dismiss()
        }
    }
}

struct HelperEnvironmentTests {
    private func path(_ inherited: String?, paths: String = "", extra: [String: String] = [:]) throws -> String? {
        let folder = temporaryFolder.appending(path: "etc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appending(path: "paths.d"), withIntermediateDirectories: true)
        try Data(paths.utf8).write(to: folder.appending(path: "paths"))
        for (name, content) in extra { try Data(content.utf8).write(to: folder.appending(path: "paths.d/\(name)")) }
        let variables = HelperEnvironment.variables(from: ["PATH": inherited, "SSH_AUTH_SOCK": "/agent"].compactMapValues(\.self), systemFolder: folder)
        #expect(variables["SSH_AUTH_SOCK"] == "/agent")
        #expect(variables.count == 2)
        return variables["PATH"]
    }

    @Test func addsFoldersAfterTheInheritedOnes() throws {
        #expect(try path("/usr/bin:/bin") == "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin")
        #expect(try path("/usr/local/bin:/mine:/usr/bin") == "/usr/local/bin:/mine:/usr/bin:/opt/homebrew/bin:/opt/local/bin")
        #expect(try path(nil) == "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin")
    }

    @Test func addsTheFoldersThatTerminalUses() throws {
        // The last line of these files often has no line break. Entries that are not absolute folders would search elsewhere.
        let extra = ["20-b": "/b with space/bin", "10-a": "/a/bin\n\nrelative\n/x:/y\n/usr/bin\n"]
        #expect(try path("/usr/bin", paths: "/usr/local/bin\n/bin\n", extra: extra)
            == "/usr/bin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/bin:/a/bin:/b with space/bin")
    }

    @Test func worksWithoutSystemFiles() {
        #expect(HelperEnvironment.variables(from: ["PATH": "/bin"], systemFolder: URL(filePath: "/nonexistent"))["PATH"]
            == "/bin:/opt/homebrew/bin:/usr/local/bin:/opt/local/bin")
    }
}
