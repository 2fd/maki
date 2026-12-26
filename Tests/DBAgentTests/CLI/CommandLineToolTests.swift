import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// The whole tool against the real server and broker, with stubs around them.
struct CommandLineToolTests {
    private let app = AppIdentity.appName

    // MARK: Without the app

    @Test func whatNeedsNoApp() async throws {
        let version = try await runTool(["--version"])
        #expect(version.code == 0 && version.output == "\(AppIdentity.cliName) \(AppIdentity.version)\n" && version.errors.isEmpty)
        let guide = try await runTool(["guide"])
        #expect(guide.code == 0 && guide.output == AgentSkill.guide && guide.errors.isEmpty)
        for command in CommandName.allCases {
            let help = try await runTool([command.rawValue, "--help"])
            #expect(help.code == 0 && help.output.contains("Usage:") && help.output.contains("\(AppIdentity.cliName) \(command.rawValue)") && help.errors.isEmpty)
        }
    }

    @Test func mistakesGoToTheStandardError() async throws {
        let json = try await runTool(["query", "shop"])
        #expect(json.code == 2 && json.output.isEmpty)
        #expect(try json.error().code == "usage")
        #expect(try await runTool(["query", "shop", "--format", "table"]).errors.hasPrefix("Error: There is no statement."))
        #expect(try await runTool(["query", "shop"]) { $0.isTerminal = true }.errors.hasPrefix("Error: There is no statement."))
    }

    // MARK: Requests

    /// CLI-3
    @Test func anApprovedQuery() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let run = try await runTool(["query", "shop", "SELECT 1", "--reason", "To see", "--limit", "7", "--timeout", "9", "--database", "other"], client: harness.client)
        #expect(run.code == 0)
        #expect(try run.object()["rowCount"] as? Int == 1)
        #expect(run.errors == "Waiting for approval in \(app)…\nApproved. Connecting…\nRunning…\n")
        let asked = try #require(harness.authority.window.questions.first)
        #expect(asked.reason == "To see" && asked.database == "other" && asked.rowLimit == 7)
        let executed = try #require(await harness.sessions.opened.first?.session.executed.first)
        #expect(executed.text == "SELECT 1" && executed.options == ExecuteOptions(rowLimit: 7, timeout: .seconds(9)))
    }

    /// CLI-2
    @Test func theUsualFormatDependsOnTheTerminal() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let run = try await runTool(["query", "shop", "SELECT 1"], client: harness.client) { $0.isTerminal = true }
        #expect(run.output == "n\n-\n1\n" && run.errors.hasSuffix("Running…\n1 row\n"))
        #expect(try await runTool(["query", "shop", "SELECT 1", "--format", "jsonl"], client: harness.client) { $0.isTerminal = true }.output == "{\"n\": 1}\n")
    }

    @Test func aStatementFromAFileIsExact() async throws {
        let harness = Harness([Harness.connection(access: .readWrite)])
        harness.authority.approveAll()
        let statement = "SELECT 'ñ\u{200b}' -- last\r\n"
        let file = try TemporaryFile(statement)
        #expect(try await runTool(["query", "shop", "--file", file.path], client: harness.client).code == 0)
        #expect(try await runTool(["query", "shop", "-"], client: harness.client, input: statement).code == 0)
        #expect(harness.authority.window.questions.map(\.operation) == Array(repeating: .query(statement: statement), count: 2))
    }

    @Test func filesThatCannotBeUsed() async throws {
        let missing = try await runTool(["query", "shop", "--file", "/does/not/exist.sql"])
        #expect(missing.code == 2)
        #expect(try missing.error().message == "“/does/not/exist.sql” could not be read: No such file or directory.")
        #expect(try await runTool(["query", "shop", "--file", TemporaryFile.folder]).error().message.contains("Is a directory"))

        let binary = try TemporaryFile(Data([0x53, 0xFF, 0xFE]))
        #expect(try await runTool(["query", "shop", "--file", binary.path]).error().message.contains("is not UTF-8 text"))
        #expect(try await runTool(["query", "shop", "-"], input: " \n").error().message == "The statement is empty.")

        let huge = try TemporaryFile(Data(repeating: UInt8(ascii: "x"), count: FrameChannel.maximumFrame + 1))
        let refused = try await runTool(["query", "shop", "--file", huge.path])
        #expect(refused.code == 2)
        #expect(try refused.error().code == "message_too_large")
        // An endless file does not hang nor fill the memory.
        #expect(try await runTool(["query", "shop", "--file", "/dev/zero"]).error().code == "message_too_large")
    }

    @Test func aDenialAndABlockedStatement() async throws {
        let harness = Harness()
        harness.authority.window.answer { _ in .denied(.deniedByUser) }
        let denied = try await runTool(["query", "shop", "SELECT 1"], client: harness.client)
        #expect(denied.code == 3 && denied.output.isEmpty)
        #expect(try denied.error().code == "denied")

        let blocked = try await runTool(["query", "shop", "DELETE FROM users"], client: harness.client)
        #expect(blocked.code == 4 && blocked.output.isEmpty)
        #expect(try blocked.error().code == "blocked_by_policy")
        #expect(try blocked.error().reasons?.isEmpty == false)
        #expect(harness.authority.window.questions.count == 1)
    }

    @Test func anErrorOfTheServerPointsAtTheStatement() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onExecute { _, _ in throw DBError.server(ServerError(message: "no such column\u{1b}[2J", code: "42703", position: 7)) }
        let run = try await runTool(["query", "shop", "SELECT x", "--format", "table"], client: harness.client)
        #expect(run.code == 1 && run.output.isEmpty)
        #expect(run.errors.hasSuffix("\nError: no such column\\u{1b}[2J (42703, line 1, column 8)\n"))
    }

    @Test func connectionsShowNoSecrets() async throws {
        let harness = Harness([Harness.connection("shop"), Harness.connection("hidden", access: .off)])
        let run = try await runTool(["connections"], client: harness.client)
        #expect(run.code == 0 && run.errors.isEmpty)
        #expect((try run.json() as? [[String: String]])?.map { $0["alias"] } == ["shop"])
        for secret in [Harness.secret, "db.internal.example", "root", "hidden"] { #expect(!run.output.contains(secret)) }
    }

    @Test func schemaOfAnObjectIsAlwaysAList() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.set(structure: ObjectStructure(ref: ObjectRef(name: "users"), columns: [ColumnInfo(name: "id", typeName: "int8", kind: .integer)]))
        let run = try await runTool(["schema", "shop", "users"], client: harness.client)
        let list = try #require(try run.json() as? [[String: Any]])
        #expect(run.code == 0 && list.map { $0["command"] as? String } == ["columns"])
        #expect(try await runTool(["schema", "shop"], client: harness.client).object()["command"] as? String == "objects")
    }

    /// LOCK-5
    @Test func aLockedApp() async throws {
        let harness = Harness(isLocked: true)
        let status = try await runTool(["status"], client: harness.client)
        #expect(status.code == 0 && status.errors.isEmpty)
        #expect(try status.object()["locked"] as? Bool == true)
        #expect(harness.lock.window.questions.isEmpty)

        harness.lock.window.answer { _ in .deniedByUser }
        let run = try await runTool(["connections"], client: harness.client)
        #expect(run.code == 3 && run.errors.hasPrefix("\(app) is locked. Waiting for the user to unlock it…\n"))
        #expect(try run.error().code == "app_locked")
    }

    @Test func aResultThatCannotBeWrittenIsNotASuccess() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let readOnly = open("/dev/null", O_RDONLY)
        defer { close(readOnly) }
        let run = try await runTool(["query", "shop", "SELECT 1"], client: harness.client) { $0.standardOutput = readOnly }
        #expect(run.code == 1)
        #expect(try run.error().message == "The output could not be written: Bad file descriptor. The statement did run: check before you repeat it.")
    }

    // MARK: Opening the app

    /// CLI-5
    @Test func aClosedAppIsOpenedOnceAndAttendsTheRequest() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let attempts = Counter(), openings = Counter()
        let client = AgentClient {
            // It takes a moment to listen after it was opened.
            guard openings.value > 0, attempts.next() > 3 else { throw AgentError(.appNotRunning, "It is not running.") }
            let (near, far) = connectedPair()
            Task { await harness.server.serve(far) }
            return near
        }
        let run = try await runTool(["query", "shop", "SELECT 1"], client: client) { $0.openApp = { openings.next() > 0 } }
        #expect(run.code == 0 && openings.value == 1)
        #expect(run.errors.hasPrefix("Opening \(app)…\nWaiting for approval in \(app)…\n"))
        #expect(harness.authority.window.questions.count == 1)
    }

    @Test func anAppThatDoesNotOpen() async throws {
        let failed = try await runTool(["connections"], client: .ofAClosedApp) { $0.openApp = { false } }
        #expect(failed.code == 5)
        #expect(try failed.error().code == "app_not_running")

        let start = ContinuousClock.now
        let silent = try await runTool(["connections"], client: .ofAClosedApp) {
            $0.openApp = { true }
            $0.openLimit = .milliseconds(300)
        }
        #expect(silent.code == 5 && ContinuousClock.now - start >= .milliseconds(300))
        #expect(try silent.error().message.contains("does not answer yet"))

        // A program that hangs is stopped at the limit.
        let hung = try await runTool(["connections"], client: .ofAClosedApp) {
            $0.openApp = { await AppLauncher.run("/bin/sleep", ["60"]) }
            $0.openLimit = .milliseconds(300)
        }
        #expect(hung.code == 5 && ContinuousClock.now - start < .seconds(30))
    }

    @Test func theAppIsOpenedOnlyWhenItIsClosed() async throws {
        #expect(try await runTool(["status"], client: .ofAClosedApp).code == 5)
        for code in [AgentErrorCode.appUnreachable, .tooManyClients, .unsupportedProtocol] {
            let run = try await runTool(["connections"], client: AgentClient { throw AgentError(code, "No.") })
            #expect(run.code == 5)
            #expect(try run.error().code == code.rawValue)
        }
    }

    @Test func theRealSocketOfAClosedApp() async throws {
        let client = AgentClient(socketPath: TemporaryFile.folder + "/dbq-no-app.sock")
        let run = try await runTool(["status"], client: client)
        #expect(run.code == 5)
        // The sandbox of these tests may forbid the socket before looking for it.
        #expect(["app_not_running", "app_unreachable"].contains(try run.error().code))
    }

    /// A sandbox that forbids the socket and a folder that cannot be read are the same for the tool.
    @Test func aSocketThatIsNotAllowedSaysWhatToAllow() async throws {
        let folder = TemporaryFolder().create(), path = folder.path + "s"
        #expect(chmod(folder.path, 0) == 0)
        defer { chmod(folder.path, 0o700) }
        let run = try await runTool(["status"], client: AgentClient(socketPath: path))
        #expect(run.code == 5)
        #expect(try run.error().code == "app_unreachable")
        let message = try run.error().message
        #expect(message.contains("allow the socket “\(path)”.") && message.contains("“sandbox.network.allowUnixSockets”"))
    }

    @Test func runningPrograms() async {
        #expect(await AppLauncher.run("/usr/bin/true", []))
        #expect(await !AppLauncher.run("/usr/bin/false", []))
        #expect(await !AppLauncher.run("/does/not/exist", []))
    }

    // MARK: Signals

    // Each one has its own signal: signals are for the whole process, and the tests run at the same time.

    @Test func aSignalWhileTheUserDecidesTakesTheRequestBack() async throws {
        let harness = Harness()
        async let running = runTool(["query", "shop", "SELECT 1"], client: harness.client) { $0.signals = [SIGUSR1] }
        _ = try await harness.authority.window.question()
        kill(getpid(), SIGUSR1)
        let run = try await running
        #expect(run.code == 128 + SIGUSR1 && run.output.isEmpty)
        #expect(try run.error().message == "Cancelled before the approval.")
        try await harness.expectNothingRan(.denied(.requesterDisconnected))
        #expect(harness.authority.window.openCount == 0)
    }

    @Test func aSignalWhileTheStatementRunsSaysThatItMayHaveRun() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let started = Counter(), stopped = Counter()
        harness.sessions.onExecute { _, _ in
            started.next()
            do { try await Task.sleep(for: .seconds(60)) } catch {
                stopped.next()
                throw error
            }
            return []
        }
        let run = try await signal(harness.client, sending: SIGUSR2) { $0.contains("Running…") && started.value == 1 }
        #expect(run.code == 7 && run.output.isEmpty)
        #expect(try run.error().code == "outcome_unknown")
        try await eventually("the server stops the statement") { stopped.value == 1 }
    }

    /// The app hears it first, and says nothing else.
    @Test func aSignalAfterTheApprovalAndBeforeTheStatement() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.sessions.onOpen { try await Task.sleep(for: .seconds(60)) }
        let run = try await signal(harness.client, sending: SIGWINCH) { $0.contains("Approved.") }
        #expect(run.code == 128 + SIGWINCH)
        #expect(try run.error().code == "cancelled" && run.error().message == "Cancelled after the approval, and before the statement ran.")
        #expect(await harness.sessions.opened[0].session.executed.isEmpty)
    }

    /// The approval was on its way when the signal arrived.
    @Test func aSignalThatCrossesWithTheApproval() async throws {
        let client = AgentClient.ofAnApp(says: [.progress(.waitingForApproval, limit: .seconds(5))], onceItLeaves: [.progress(.connecting, limit: .seconds(5)), .progress(.running, limit: .seconds(5))])
        let run = try await signal(client, sending: SIGVTALRM) { $0.contains("Waiting for approval") }
        #expect(run.code == 7 && run.output.isEmpty)
        #expect(try run.error().code == "outcome_unknown" && run.error().message == "Stopped after the approval. The statement may have run. Check before you repeat it.")
    }

    /// `nohup makisql …` goes on when its terminal closes.
    @Test func aSignalThatIsIgnoredStaysThatWay() async throws {
        let harness = Harness(), previous = Darwin.signal(SIGURG, SIG_IGN)
        defer { Darwin.signal(SIGURG, previous) }
        async let running = runTool(["query", "shop", "SELECT 1"], client: harness.client) { $0.signals = [SIGURG] }
        _ = try await harness.authority.window.question()
        kill(getpid(), SIGURG)
        try await Task.sleep(for: .milliseconds(50))
        try await harness.authority.approve()
        #expect(try await running.code == 0)
    }

    /// Runs a query and sends the signal when `isTime`, which gets what the tool said so far.
    private func signal(_ client: AgentClient, sending number: Int32, when isTime: @escaping @Sendable (String) -> Bool) async throws -> ToolRun {
        let errors = try TemporaryFile()
        async let running = runTool(["query", "shop", "SELECT 1"], client: client, errors: errors) { $0.signals = [number] }
        try await eventually("it is time for the signal") { (try? errors.contents()).map(isTime) == true }
        kill(getpid(), number)
        return try await running
    }
}

/// A counter for callbacks.
final class Counter: Sendable {
    private let state = Mutex(0)
    var value: Int { state.withLock { $0 } }
    @discardableResult func next() -> Int { state.withLock { $0 += 1; return $0 } }
}
