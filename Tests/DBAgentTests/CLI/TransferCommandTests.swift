import DBCore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent

/// CLI-7: `dump` and `restore`, against the real server and broker.
struct TransferCommandTests {
    private let folder = TemporaryFolder().create()
    private let app = AppIdentity.appName
    private var output: String { folder.path + "shop.dump" }

    private func mode(_ path: String) -> mode_t? {
        var status = stat()
        return lstat(path, &status) == 0 ? status.st_mode & 0o777 : nil
    }

    private func text(_ path: String) -> String? { (try? Data(contentsOf: URL(filePath: path))).map { String(decoding: $0, as: UTF8.self) } }

    // MARK: Dump

    @Test func aDumpGetsItsNameWhenItIsComplete() async throws {
        let harness = Harness(), folder = folder, partial = output + ".partial"
        harness.dumps.onDump { _, file, _ in
            #expect(folder.names == ["shop.dump.partial"] && mode(partial) == 0o600)
            try file.writeAll(Data("a dump".utf8))
            return DumpReport(objects: 2, items: nil, bytes: 6, warnings: ["No permission to read “secret”."])
        }
        async let running = runTool(["dump", "shop", "--output", output, "--table", "users", "--table=orders", "--data-only", "--format", "sql", "--reason", "To test", "--database", "other"],
                                    client: harness.client)
        let request = try await harness.authority.window.question()
        // What the kernel says, which is what the tool really opened.
        #expect(request.operation == .dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "users"), ObjectRef(name: "orders")], content: .dataOnly), path: kernelPath(partial)))
        #expect(request.reason == "To test" && request.database == "other")
        try await harness.authority.approve()

        let run = try await running
        #expect(run.code == 0)
        #expect(run.errors == "Waiting for approval in \(app)…\nApproved. Dumping…\n")
        let result = try run.object()
        #expect(Set(result.keys) == ["path", "format", "bytes", "objects", "items", "warnings"])
        #expect(result["path"] as? String == kernelPath(output) && result["format"] as? String == "sql" && result["bytes"] as? Int == 6 && result["objects"] as? Int == 2)
        #expect(result["items"] is NSNull && result["warnings"] as? [String] == ["No permission to read “secret”."])
        #expect(run.output.split(separator: "\n").count == 1)
        #expect(folder.names == ["shop.dump"] && text(output) == "a dump" && mode(output) == 0o600)
    }

    @Test func theResultInATerminal() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let run = try await runTool(["dump", "shop", "--output", output], client: harness.client) { $0.isTerminal = true }
        #expect(run.output == "path     \(kernelPath(output))\nformat   custom\nbytes    6\nobjects  2\nitems    30\n")
    }

    @Test func aFileThatExistsIsOnlyReplacedWithForce() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        try Data("mine".utf8).write(to: URL(filePath: output))
        let refused = try await runTool(["dump", "shop", "--output", output])
        #expect(refused.code == 2)
        #expect(try refused.error().message == "“\(output)” already exists. Use another name, or --force to replace it.")
        #expect(text(output) == "mine" && folder.names == ["shop.dump"])

        harness.dumps.onDump { _, _, _ in throw DBError.server(ServerError(message: "no")) }
        #expect(try await runTool(["dump", "shop", "--output", output, "--force"], client: harness.client).code == 1)
        #expect(text(output) == "mine" && folder.names == ["shop.dump"])

        harness.dumps.onDump { _, file, _ in
            try file.writeAll(Data("new".utf8))
            return DumpReport(objects: 1, bytes: 3)
        }
        #expect(try await runTool(["dump", "shop", "--output", output, "--force"], client: harness.client).code == 0)
        #expect(text(output) == "new" && folder.names == ["shop.dump"] && mode(output) == 0o600)
    }

    @Test func aFileThatAppearsMeanwhileIsNotReplaced() async throws {
        let harness = Harness(), output = output
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try Data("mine".utf8).write(to: URL(filePath: output))
            return DumpReport(objects: 1, bytes: 3)
        }
        let run = try await runTool(["dump", "shop", "--output", output], client: harness.client)
        #expect(run.code == 1 && run.output.isEmpty)
        #expect(try run.error().code == "file_error")
        #expect(try run.error().message.contains("appeared while the dump was written"))
        #expect(text(output) == "mine" && folder.names == ["shop.dump"])
    }

    /// A link could lead the dump to another file.
    @Test func thePartialFileIsAlwaysNew() async throws {
        let victim = folder.path + "victim"
        try Data("mine".utf8).write(to: URL(filePath: victim))
        #expect(symlink(victim, output + ".partial") == 0)
        let run = try await runTool(["dump", "shop", "--output", output, "--force"])
        #expect(run.code == 2)
        #expect(try run.error().message.hasPrefix("“\(output).partial” already exists. Another dump may be writing it."))
        #expect(text(victim) == "mine" && folder.names == ["shop.dump.partial", "victim"])
    }

    @Test func placesWhereADumpCannotGo() async throws {
        mkdir(folder.path + "place", 0o700)
        symlink(folder.path + "nowhere", folder.path + "link")
        for (path, message) in [
            (folder.path + "place", "already exists, and it is not a file."), (folder.path + "link", "already exists, and it is not a file."), (folder.path + "place/", "is not the name of a file."),
            (folder.path + "place/..", "is not the name of a file."), (folder.path + "missing/a.dump", "could not be opened: No such file or directory."),
            (folder.path + String(repeating: "x", count: 250), "could not be created: File name too long."),
        ] {
            let run = try await runTool(["dump", "shop", "--output", path, "--force"])
            #expect(run.code == 2)
            #expect(try run.error().code == "invalid_file" && run.error().message.hasSuffix(message), "\(run.errors)")
        }
        #expect(folder.names == ["link", "place"])
    }

    @Test func nothingIsLeftWhenItIsNotDone() async throws {
        let harness = Harness()
        harness.authority.window.answer { _ in .denied(.deniedByUser) }
        let denied = try await runTool(["dump", "shop", "--output", output], client: harness.client)
        #expect(denied.code == 3 && folder.names == [])
        #expect(try await runTool(["dump", "nothing", "--output", output], client: harness.client).code == 2)
        #expect(try await runTool(["dump", "shop", "--output", output], client: .ofAClosedApp) { $0.openApp = { false } }.code == 5)
        #expect(folder.names == [])
    }

    @Test func theAppThatGoesAwayLeavesNothing() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        async let running = runTool(["dump", "shop", "--output", output], client: harness.client)
        try await eventually("it is running") { !harness.dumps.started.isEmpty }
        #expect(folder.names == ["shop.dump.partial"])
        await harness.server.stop()
        #expect(try await running.code == 5)
        #expect(folder.names == [])

        // This one crashes: there is no reply at all.
        let crashing = AgentClient {
            let (near, far) = connectedPair()
            _ = Task {
                let channel = FrameChannel(owning: far)
                _ = try await channel.receive()
                try await channel.send(try WireCoding.encode(ServerMessage.hello(version: wireVersion)))
                _ = try await channel.receive()
                try await channel.send(try WireCoding.encode(ServerMessage.progress(.running, limit: .seconds(5))))
            }
            return near
        }
        let dump = try await runTool(["dump", "shop", "--output", output], client: crashing)
        #expect(dump.code == 5)
        #expect(try dump.error().message == "\(app) stopped answering while the dump was running. It is not complete.")
        #expect(folder.names == [])
        try Data().write(to: URL(filePath: output))
        let restore = try await runTool(["restore", "shop", output], client: crashing)
        #expect(restore.code == 7)
        #expect(try restore.error().message == "\(app) stopped answering while the restore was running. It may have run. Check before you repeat it.")
    }

    /// It is not the file of the tool any more, so it is neither named nor deleted.
    @Test func aPartialFileThatWasReplacedIsLeftAlone() async throws {
        let harness = Harness(), partial = output + ".partial"
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            unlink(partial)
            try Data("other".utf8).write(to: URL(filePath: partial))
            return DumpReport(objects: 1, bytes: 3)
        }
        let run = try await runTool(["dump", "shop", "--output", output], client: harness.client)
        #expect(run.code == 1)
        #expect(try run.error().message == "“\(output).partial” was moved or replaced while the dump was written.")
        #expect(folder.names == ["shop.dump.partial"] && text(partial) == "other")
    }

    /// DMP-4: a disk in the network can say only at the end that it is full.
    @Test(arguments: [ENOSPC, EIO, EDQUOT]) func aDumpThatDoesNotReachTheDiskIsNotComplete(_ code: Int32) async throws {
        let harness = Harness()
        harness.authority.approveAll()
        try Data("old".utf8).write(to: URL(filePath: output))
        let run = try await runTool(["dump", "shop", "--output", output, "--force"], client: harness.client) { $0.synchronize = { _ in SystemError(code: code) } }
        #expect(run.code == 1 && run.output.isEmpty)
        #expect(try run.error().code == "file_error" && run.error().message == "“\(output)” could not be written to the disk: \(SystemError(code: code).message). The dump was deleted.")
        #expect(folder.names == ["shop.dump"] && text(output) == "old")
    }

    /// Some disks cannot do it, and a signal can interrupt it.
    @Test func aDiskThatCannotPromiseItIsNotToBlame() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        for codes in [[EINVAL], [ENOTSUP], [EINTR, EINTR, 0]] {
            let calls = Counter()
            let run = try await runTool(["dump", "shop", "--output", output, "--force"], client: harness.client) {
                $0.synchronize = { _ in
                    let code = codes[calls.next() - 1]
                    return code == 0 ? nil : SystemError(code: code)
                }
            }
            #expect(run.code == 0 && calls.value == codes.count && text(output) == "a dump")
        }
    }

    @Test func aResultThatNobodyCanReadIsStillADump() async throws {
        let harness = Harness()
        harness.authority.approveAll()
        let readOnly = open("/dev/null", O_RDONLY)
        defer { close(readOnly) }
        let run = try await runTool(["dump", "shop", "--output", output], client: harness.client) { $0.standardOutput = readOnly }
        #expect(run.code == 1)
        #expect(try run.error().message == "The output could not be written: Bad file descriptor. The dump is complete.")
        #expect(folder.names == ["shop.dump"])
    }

    // MARK: Restore

    @Test func aRestore() async throws {
        let harness = Harness([Harness.writable])
        harness.authority.approveAll()
        try Data("a dump".utf8).write(to: URL(filePath: output))
        let run = try await runTool(["restore", "shop", output, "--replace-existing", "--keep-ownership"], client: harness.client)
        #expect(run.code == 0)
        #expect(run.errors == "Reading the file…\nWaiting for approval in \(app)…\nApproved. Restoring…\n")
        #expect(harness.dumps.started == [.restore(Data("a dump".utf8), RestoreOptions(replacesExisting: true, skipsOwnership: false))])
        let result = try run.object()
        #expect(result["path"] as? String == kernelPath(output) && result["items"] as? Int == 5 && result["warnings"] as? [String] == [])

        _ = try await runTool(["restore", "shop", output], client: harness.client)
        #expect(harness.dumps.started.last == .restore(Data("a dump".utf8), RestoreOptions(replacesExisting: false, skipsOwnership: true)))
        let grid = try await runTool(["restore", "shop", output, "--format", "csv"], client: harness.client)
        #expect(grid.output == "path,format,bytes,objects,items,warnings\r\n\(kernelPath(output)),custom,6,1,5,[]\r\n")
    }

    @Test func filesThatCannotBeRestored() async throws {
        #expect(mkfifo(folder.path + "pipe", 0o600) == 0)
        for (path, message) in [(folder.path + "missing", "could not be read: No such file or directory."), (folder.path, "is not a file."), (folder.path + "pipe", "is not a file."), ("/dev/null", "is not a file.")] {
            let run = try await runTool(["restore", "shop", path])
            #expect(run.code == 2)
            #expect(try run.error().code == "invalid_file" && run.error().message == "“\(path)” \(message)")
        }
        let harness = Harness()
        try Data("a dump".utf8).write(to: URL(filePath: output))
        let blocked = try await runTool(["restore", "shop", output], client: harness.client)
        #expect(blocked.code == 4)
        #expect(try blocked.error().code == "blocked_by_policy")
    }

    // MARK: Signals and progress

    @Test func aSignalLeavesNoDump() async throws {
        let harness = Harness(), errors = try TemporaryFile(), stopped = Counter()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, _ in
            do { try await Task.sleep(for: .seconds(60)) } catch {
                stopped.next()
                throw error
            }
            return DumpReport(objects: 0, bytes: 0)
        }
        async let running = runTool(["dump", "shop", "--output", output], client: harness.client, errors: errors) { $0.signals = [SIGINFO] }
        try await eventually("it is running") { (try? errors.contents())?.contains("Dumping…") == true && !harness.dumps.started.isEmpty }
        kill(getpid(), SIGINFO)
        let run = try await running
        #expect(run.code == 128 + SIGINFO)
        #expect(try run.error().message == "Cancelled. The dump was not complete, and its file was deleted.")
        #expect(folder.names == [])
        try await eventually("the server stops") { stopped.value == 1 }
    }

    @Test func aSignalDuringARestoreSaysThatItMayHaveRun() async throws {
        let harness = Harness([Harness.writable]), errors = try TemporaryFile()
        harness.authority.approveAll()
        harness.dumps.onRestore { _, _, _ in
            try await Task.sleep(for: .seconds(60))
            return DumpReport(objects: 0, bytes: 0)
        }
        try Data("a dump".utf8).write(to: URL(filePath: output))
        async let running = runTool(["restore", "shop", output], client: harness.client, errors: errors) { $0.signals = [SIGIO] }
        try await eventually("it is running") { (try? errors.contents())?.contains("Restoring…") == true }
        kill(getpid(), SIGIO)
        let run = try await running
        #expect(run.code == 7)
        #expect(try run.error().message == "Stopped after the approval. The restore may have run. Check before you repeat it.")
        #expect(folder.names == ["shop.dump"])
    }

    @Test func progressIsOneLineInATerminal() async throws {
        let harness = Harness(), errors = try TemporaryFile()
        harness.authority.approveAll()
        harness.dumps.onDump { _, _, progress in
            progress(DumpProgress(current: "public.orders", completedObjects: 3, totalObjects: 9, bytes: 1_200_000))
            try await eventually("it is shown") { (try? errors.contents())?.contains("orders") == true }
            return DumpReport(objects: 9, bytes: 2)
        }
        let run = try await runTool(["dump", "shop", "--output", output], client: harness.client, errors: errors) { $0.isStatusTerminal = true }
        #expect(run.errors.hasPrefix("Waiting for approval in \(app)…\nApproved. Dumping…\n\r\u{1B}[2K\u{1B}[?7lDumping"))
        #expect(run.errors.contains("\r\u{1B}[2K\u{1B}[?7lDumping public.orders: 3 of 9 objects, 1.2 MB\u{1B}[?7h"))
        #expect(run.errors.hasSuffix("\r\u{1B}[2K") && run.errors.count(where: { $0 == "\n" }) == 2)
    }
}

/// What the tool says while it works.
struct StatusOutputTests {
    @Test func linesTakeThePlaceOfTheOneThatChanges() throws {
        let file = try TemporaryFile(), status = StatusOutput(file.descriptor, isTerminal: true)
        status.say("a")
        status.show("1")
        status.say("b")
        status.clear()
        #expect(try file.contents() == "a\n\r\u{1B}[2K\u{1B}[?7l1\u{1B}[?7h\r\u{1B}[2Kb\n")
    }

    /// Whoever reads a file or a pipe, such as an agent, keeps every line.
    @Test func elsewhereThereAreFewLines() throws {
        let file = try TemporaryFile(), status = StatusOutput(file.descriptor, isTerminal: false)
        for number in 0..<1_000 { status.show("\(number)") }
        status.clear()
        #expect(try file.contents().isEmpty)

        var lines = SparseLines()
        let start = ContinuousClock.now
        let shown = (0...7_200).filter { lines.isTime(at: start + .seconds($0)) }
        #expect(shown.prefix(6) == [10, 30, 70, 150, 310, 610] && shown.count < 30)
    }

    @Test(arguments: [
        (DumpProgress(), "Dumping…"), (DumpProgress(current: "a\u{1B}[2J\n", completedObjects: 1, bytes: 1_000), "Dumping a\\u{1b}[2J\\n: 1 object, 1 kB"),
        (DumpProgress(completedObjects: 1, totalObjects: 4, bytes: 500_000_000, totalBytes: 2_000_000_000), "Dumping: 1 of 4 objects, 500 MB of 2 GB (25%)"),
        (DumpProgress(bytes: 9, totalBytes: 3), "Dumping: 9 bytes of 3 bytes (100%)"), (DumpProgress(bytes: .max, totalBytes: 0), "Dumping: 9,223.37 PB"),
    ])
    func progress(_ progress: DumpProgress, _ line: String) { #expect(progress.line("Dumping") == line) }
}
