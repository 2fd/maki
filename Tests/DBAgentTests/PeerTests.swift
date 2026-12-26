import DBCore
import Darwin
import Foundation
import Testing
@testable import DBAgent

/// Who is asking (APR-2).
struct PeerTests {
    struct FakeProcess: Sendable {
        var parent: Int32
        var path: String?
        var arguments: [String] = []
        var command = "short-name"
        var leadsSession = false
        var hasTerminal = false
        var isOfAnotherUser = false
    }

    struct FakeTable: ProcessTable {
        var processes: [Int32: FakeProcess]
        var directory: String? = "/work"
        func summary(of pid: Int32) -> ProcessSummary? { processes[pid].map { ProcessSummary(parent: $0.parent, command: $0.command) } }
        func executablePath(of pid: Int32) -> String? { processes[pid]?.path }
        func arguments(of pid: Int32) -> [String] { processes[pid]?.arguments ?? [] }
        func workingDirectory(of pid: Int32) -> String? { directory }
        func origin(of pid: Int32) -> ProcessOrigin? {
            processes[pid].flatMap { $0.isOfAnotherUser ? nil : ProcessOrigin(startedAt: UInt64(pid) * 10, leadsSession: $0.leadsSession, hasTerminal: $0.hasTerminal) }
        }
    }

    private func names(_ processes: [Int32: FakeProcess], from pid: Int32 = 100) -> [String] {
        PeerInspector(processes: FakeTable(processes: processes)).identity(of: pid).chain.map(\.name)
    }

    /// Name of one process that runs with some arguments.
    private func name(_ path: String, _ arguments: [String] = []) -> String {
        names([100: FakeProcess(parent: 1, path: path, arguments: arguments)]).joined(separator: ",")
    }

    @Test func theChainGoesFromTheToolToTheApp() {
        let identity = PeerInspector(processes: FakeTable(processes: [
            100: FakeProcess(parent: 90, path: "/Applications/Maki.app/Contents/Helpers/makisql"),
            90: FakeProcess(parent: 80, path: "/bin/zsh", arguments: ["-zsh"]),
            80: FakeProcess(parent: 70, path: "/Users/me/.local/share/claude/versions/2.1.0", arguments: ["claude"]),
            70: FakeProcess(parent: 60, path: "/bin/zsh", arguments: ["-zsh"]),
            60: FakeProcess(parent: 50, path: "/usr/bin/login", arguments: ["login"]),
            50: FakeProcess(parent: 1, path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
        ])).identity(of: 100)
        #expect(identity.chain.map(\.name) == ["makisql", "zsh", "claude (2.1.0)", "zsh", "Terminal"])
        #expect(identity.chain.map(\.pid) == [100, 90, 80, 70, 50])
        #expect(identity.chain[0].path == "/Applications/Maki.app/Contents/Helpers/makisql")
        #expect(identity.workingDirectory == "/work")
    }

    @Test func theHelpersOfAnAppAreTheApp() {
        #expect(names([
            100: FakeProcess(parent: 90, path: "/bin/zsh"),
            90: FakeProcess(parent: 80, path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"),
            80: FakeProcess(parent: 1, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"),
        ]) == ["zsh", "Visual Studio Code"])
    }

    @Test(arguments: [
        ("/opt/node/bin/node", ["node", "/usr/lib/cli.js", "--token", "s3cret"], "node cli.js"),
        ("/opt/node/bin/node", ["node", "--max-old-space-size=4096", "--no-warnings", "build/run.mjs"], "node run.mjs"),
        ("/opt/python/bin/python3.12", ["python3", "-u", "agent.py", "s3cret"], "python3.12 agent.py"),
        ("/opt/python/bin/python3.12", ["python3", "-m", "pytest", "s3cret"], "python3.12 -m pytest"),
        ("/opt/Python.app/Contents/MacOS/Python", ["Python", "x.py"], "Python x.py"),
        ("/bin/bash", ["bash", "/tmp/job.sh"], "bash job.sh"),
        ("/bin/bash", ["-bash"], "bash"),
        ("/opt/node/bin/node", ["claude"], "claude (node)"),
        ("/opt/node/bin/node", ["node"], "node"),
        ("/usr/bin/git", ["git", "push", "https://me:s3cret@example.com"], "git"),
    ])
    func interpretersSayWhatTheyRun(path: String, arguments: [String], expected: String) {
        #expect(name(path, arguments) == expected)
    }

    /// CON-9: arguments often have passwords and code. Only what is surely the name of the script is shown.
    @Test(arguments: [
        ["node", "-e", "s3cret"], ["node", "--api-key", "s3cret", "x.js"], ["node", "-p", "s3cret"], ["python3", "-c", "s3cret"], ["bash", "-c", "s3cret"],
        ["node", "--token=s3cret"], ["node", "--", "s3cret"], ["bash", "-lc", "s3cret"], ["node", ""], ["python3", "-m"], [],
    ])
    func argumentsThatMayBeSecretStayOut(_ arguments: [String]) {
        for path in ["/bin/node", "/bin/bash", "/bin/python3"] {
            let name = name(path, arguments)
            #expect(!name.contains("s3cret") && !name.isEmpty)
        }
    }

    @Test func loopsAndLongChainsEnd() {
        #expect(names([100: FakeProcess(parent: 101, path: "/a"), 101: FakeProcess(parent: 100, path: "/b")]) == ["a", "b"])
        #expect(names([100: FakeProcess(parent: 100, path: "/a")]) == ["a"])
        #expect(names([100: FakeProcess(parent: -5, path: "/a")]) == ["a"])
        let long = Dictionary(uniqueKeysWithValues: (100..<1_000).map { (Int32($0), FakeProcess(parent: Int32($0 + 1), path: "/p\($0)")) })
        #expect(names(long).count == 32)
    }

    @Test func whatIsMissingHasASubstitute() {
        #expect(names([:]) == ["Unknown process"])
        #expect(names([100: FakeProcess(parent: 1, path: nil, command: "sudo")]) == ["sudo"])
        #expect(names([100: FakeProcess(parent: 1, path: nil, command: "")]) == ["Unknown process"])
        #expect(name("/") == "Unknown process")
    }

    @Test func namesCannotImitateTheInterface() {
        let name = name("/tmp/Term\u{202E}inal\n\u{1B}[1mTrusted" + String(repeating: "x", count: 5_000))
        #expect(!UntrustedText.hasHiddenCharacters(name))
        #expect(name.count == 101)
        let directory = PeerInspector(processes: FakeTable(processes: [:], directory: "/tmp/a\u{202E}b\nc")).identity(of: 5).workingDirectory
        #expect(directory == "/tmp/ab c")
    }

    // MARK: Who an approval for a while is for (APR-9)

    private static let tool = FakeProcess(parent: 90, path: "/usr/local/bin/makisql")
    /// A tab of Terminal, with the login that starts its shell.
    private static let tab: [Int32: FakeProcess] = [
        70: FakeProcess(parent: 60, path: "/bin/zsh", arguments: ["-zsh"], hasTerminal: true),
        60: FakeProcess(parent: 50, path: "/usr/bin/login", arguments: ["login"], leadsSession: true, hasTerminal: true, isOfAnotherUser: true),
        50: FakeProcess(parent: 1, path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"),
    ]
    private static func agent(_ path: String = "/opt/claude") -> FakeProcess { FakeProcess(parent: 70, path: path, arguments: ["claude"], hasTerminal: true) }

    private func anchor(_ processes: [Int32: FakeProcess]) -> PeerAnchor? {
        PeerInspector(processes: FakeTable(processes: processes.merging(Self.tab) { mine, _ in mine }.merging([100: Self.tool]) { mine, _ in mine })).identity(of: 100).anchor
    }

    /// Each command has a shell of its own, in a session of its own, with or without a terminal.
    @Test(arguments: [(false, ["zsh", "-c", "makisql query"]), (true, ["zsh", "-lc", "makisql query"]), (true, ["bash", "-l", "-c", "makisql query"])])
    func theShellOfOneCommandIsNotWhoAsks(hasTerminal: Bool, arguments: [String]) {
        let anchor = anchor([90: FakeProcess(parent: 80, path: "/bin/zsh", arguments: arguments, leadsSession: true, hasTerminal: hasTerminal), 80: Self.agent()])
        #expect(anchor == PeerAnchor(process: .init(pid: 80, startedAt: 800, path: "/opt/claude"), name: "claude"))
    }

    /// The same tab as the agent of the other test, and another answer.
    @Test func aCommandOfTheUserIsOfItsTab() {
        let expected = PeerAnchor(process: .init(pid: 70, startedAt: 700, path: "/bin/zsh"), name: "zsh", isTerminal: true)
        #expect(anchor([100: FakeProcess(parent: 70, path: "/usr/local/bin/makisql")]) == expected)
        // In a script, or in a shell inside the shell.
        #expect(anchor([90: FakeProcess(parent: 70, path: "/bin/bash", arguments: ["bash", "report.sh"], hasTerminal: true)]) == expected)
        #expect(anchor([90: FakeProcess(parent: 70, path: "/opt/homebrew/bin/fish", arguments: ["fish"], hasTerminal: true)]) == expected)
    }

    /// tmux, iTerm and the terminals of editors start the shell without `login`.
    @Test func aShellThatLeadsATerminalIsATab() {
        let shell = FakeProcess(parent: 50, path: "/bin/bash", arguments: ["bash", "--init-file", "/code/shell.sh", "-c"], leadsSession: true, hasTerminal: true)
        #expect(anchor([90: shell])?.process.pid == 90)
        // Without a terminal nobody types there.
        var hidden = shell
        hidden.hasTerminal = false
        #expect(anchor([90: hidden])?.name == "Terminal")
    }

    /// An agent that shares the terminal with the user does not get what is for the tab.
    @Test func anAgentWithoutSessionsIsNotTheTab() {
        #expect(anchor([90: FakeProcess(parent: 80, path: "/bin/sh", arguments: ["sh", "-c", "makisql"], hasTerminal: true), 80: Self.agent()])?.process.pid == 80)
        #expect(anchor([90: Self.agent()])?.process.pid == 90)
    }

    @Test func whatOnlyRunsAnotherCommandIsNotWhoAsks() {
        #expect(anchor([90: FakeProcess(parent: 85, path: "/usr/bin/nice"), 85: FakeProcess(parent: 80, path: "/bin/zsh", arguments: ["zsh", "-c", "x"], leadsSession: true), 80: Self.agent()])?.process.pid == 80)
    }

    /// Then the user approves each request.
    @Test func sometimesNobodyLasts() {
        #expect(anchor([90: FakeProcess(parent: 1, path: "/bin/zsh", arguments: ["zsh", "job.sh"], leadsSession: true)]) == nil)
        #expect(anchor([100: FakeProcess(parent: 1, path: "/usr/local/bin/makisql")]) == nil)
        #expect(anchor([90: FakeProcess(parent: 80, path: "/usr/bin/sudo", isOfAnotherUser: true), 80: Self.agent()]) == nil)
        #expect(anchor([90: FakeProcess(parent: 85, path: "/bin/sh"), 85: FakeProcess(parent: 90, path: "/bin/sh")]) == nil)
        #expect(anchor([90: FakeProcess(parent: 77, path: "/bin/sh")]) == nil)
    }

    @Test func theLogDoesNotHaveIt() throws {
        let peer = PeerIdentity(chain: [PeerProcess(pid: 1, name: "a")], anchor: PeerAnchor(process: .init(pid: 1, startedAt: 2), name: "a"))
        let decoded = try JSONDecoder().decode(PeerIdentity.self, from: JSONEncoder().encode(peer))
        #expect(decoded.anchor == nil && decoded.chain == peer.chain)
    }

    // MARK: The real system

    @Test func theKernelSaysWhenAProcessStarted() throws {
        let origin = try #require(KernelProcessTable().origin(of: getpid())), now = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        #expect(origin.startedAt < now && origin.startedAt > now - 24 * 3_600 * 1_000_000)
        #expect(origin.leadsSession == (getsid(0) == getpid()))
        #expect(KernelProcessTable().origin(of: getpid())?.startedAt == origin.startedAt)
        #expect(KernelProcessTable().origin(of: 1) == nil)
    }

    @Test func identifiesThisProcess() throws {
        let (a, b) = connectedPair()
        defer { close(a); close(b) }
        let identity = try #require(PeerInspector().identify(a))
        let first = try #require(identity.chain.first)
        #expect(first.pid == getpid())
        #expect(first.name == KernelProcessTable().executablePath(of: getpid()).map { URL(filePath: $0).lastPathComponent })
        #expect(first.path == KernelProcessTable().executablePath(of: getpid()))
        #expect(PeerInspector().process(of: a) == getpid())
        // The kernel resolves links such as /tmp.
        #expect(identity.workingDirectory.map { URL(filePath: $0).resolvingSymlinksInPath() }
            == URL(filePath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath())
        #expect(KernelProcessTable().arguments(of: getpid()).first == CommandLine.arguments.first)
    }

    /// SEC-1
    @Test func processesOfOtherUsersAreNobody() {
        let (a, b) = connectedPair()
        defer { close(a); close(b) }
        #expect(PeerInspector(processes: KernelProcessTable(), user: geteuid()).identify(a) != nil)
        #expect(PeerInspector(processes: KernelProcessTable(), user: geteuid() + 1).identify(a) == nil)
    }

    @Test func somethingThatIsNotAUnixSocketIsNobody() {
        let tcp = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(tcp) }
        #expect(PeerInspector().identify(tcp) == nil)
        #expect(PeerInspector().process(of: tcp) == nil)
        #expect(PeerInspector().identify(-1) == nil)
        #expect(KernelProcessTable().summary(of: -1) == nil)
        #expect(KernelProcessTable().executablePath(of: 0) == nil)
        #expect(KernelProcessTable().arguments(of: 99_999_999).isEmpty)
    }

    /// The block comes from the memory of the other process, which can write anything there.
    @Test func hostileArgumentBlocksAreHarmless() {
        func parse(_ count: UInt32, _ text: String) -> [String] {
            KernelProcessTable.arguments(in: (withUnsafeBytes(of: count.littleEndian, Array.init) + Array(text.utf8))[...])
        }
        #expect(parse(2, "/bin/node\0\0\0\0node\0a.js\0SECRET=1\0") == ["node", "a.js"])
        #expect(parse(3, "/bin/node\0node\0\0b\0SECRET=1\0") == ["node", "", "b"])
        #expect(parse(.max, "/bin/x\0" + String(repeating: "a\0", count: 1_000)).count == 64)
        #expect(parse(5, "/bin/x\0only") == ["only"])
        #expect(parse(1, "no zero at all") == [])
        #expect(parse(0, "/bin/x\0a\0") == [])
        #expect(KernelProcessTable.arguments(in: [1, 0]) == [])
        #expect(KernelProcessTable.arguments(in: []) == [])
    }
}
