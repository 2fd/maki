import CryptoKit
import DBCore
import DBStore
import Darwin
import Foundation
import Synchronization
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// Dumps and restores from the real broker to the panel and the log (DMP-6, DMP-13).
@MainActor
struct TransferBrokerTests {
    private let folder: TemporaryFolder
    private let harness = ApprovalHarness()
    private let dumps = StubDumps(DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", objects: ["public.orders"], warnings: ["Creates the extension “dblink”."]))
    private let broker: AgentBroker
    private let history: HistoryStore
    /// As the kernel gives it, without links.
    private let root: String

    init() throws {
        folder = try TemporaryFolder()
        root = try #require(realpath(folder.url.path(percentEncoded: false), nil).map { path in
            defer { free(path) }
            return String(cString: path)
        })
        let directory = StubDirectory(connections: [makeConnection(access: .readWrite)])
        history = HistoryStore(url: folder.url.appending(path: "history.sqlite"))
        broker = AgentBroker(connections: directory, policies: StubPolicies(), authority: harness.coordinator, lock: OpenLock(), sessions: NoServer(), dumps: dumps,
                             copies: PrivateCopies(folder: folder.url.appending(path: "copies")), audit: StoreAuditSink(history: history, connections: directory))
        harness.coordinator.connect(to: broker)
    }

    private func send(_ operation: AgentJob.Operation, _ name: String, _ flags: Int32, _ use: RequestFile.Use) async throws -> Task<Result<AgentReply, AgentError>, Never> {
        let descriptor = open(folder.url.appending(path: name).path(percentEncoded: false), flags, 0o600)
        try #require(descriptor >= 0)
        let file = try await RequestFile(OwnedDescriptor(descriptor), for: use)
        let reply = Task { () -> Result<AgentReply, AgentError> in
            do throws(AgentError) {
                return .success(try await broker.handle(.run(AgentJob(connection: "shop", operation: operation)), with: file, from: makePeer(), progress: { _, _ in }))
            } catch { return .failure(error) }
        }
        try await eventually("it is shown") { harness.presenter.current != nil }
        return reply
    }

    private func shown() throws -> TransferContent {
        guard case .transfer(let transfer)? = harness.presenter.current?.content.subject else { throw Timeout(description: "It is not a transfer") }
        return transfer
    }

    private func approve() async throws {
        #expect(!harness.device.isSensorOn, "A finger that was already there would count")
        await harness.clock.advance(.milliseconds(600))
        try harness.device.answer(.succeeded)
    }

    private func logged() async throws -> ActivityItem { ActivityItem(try #require(try await history.page().entries.first)) }

    @Test func anApprovedRestoreRunsTheBytesThatWereShown() async throws {
        let data = Data("PGDMP and more".utf8)
        try data.write(to: folder.url.appending(path: "shop.dump"))
        let reply = try await send(.restore(RestoreOptions(replacesExisting: true)), "shop.dump", O_RDONLY, .toRead)
        let content = try shown()
        #expect(content.path == "\(root)/shop.dump" && content.objects == ["public.orders"])
        #expect(content.sha256 == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        #expect(harness.presenter.current?.content.effect?.title == "Can destroy data")
        #expect(harness.presenter.current?.content.warnings.contains { $0.message == "Creates the extension “dblink”." } == true)
        // Too late: the copy is what runs.
        try Data("something else".utf8).write(to: folder.url.appending(path: "shop.dump"))
        try await approve()
        guard case .success(.transfer(let transfer)) = await reply.value else { return #expect(Bool(false), "It did not run") }
        #expect(transfer.items == 5 && dumps.restored.withLock { $0 } == [data])
        let item = try await logged()
        #expect(item.outcome.title == "Restored" && item.result == "1 object, 5 rows" && item.transfer?.sha256 == content.sha256)
    }

    @Test func anApprovedDumpIsWritten() async throws {
        let reply = try await send(.dump(format: nil, objects: ["public.orders"], content: .dataOnly), "shop.dump.partial", O_WRONLY | O_CREAT | O_EXCL, .toWrite)
        let content = try shown()
        #expect(content.path == "\(root)/shop.dump.partial" && content.hasTemporaryName)
        #expect(content.objects == ["public.orders"] && content.contents == "1 object, data only")
        #expect(harness.presenter.current?.content.warnings.isEmpty == true)
        try await approve()
        guard case .success(.transfer) = await reply.value else { return #expect(Bool(false), "It did not run") }
        #expect(try String(contentsOf: folder.url.appending(path: "shop.dump.partial"), encoding: .utf8) == "a dump")
        let item = try await logged()
        #expect(item.entry.file == HistoryFile(path: "\(root)/shop.dump", bytes: 6) && item.warnings.count == 1 && item.outcome.tone == .warning)
    }

    @Test func aDeniedRestoreLeavesTheDatabaseAlone() async throws {
        try Data("PGDMP".utf8).write(to: folder.url.appending(path: "shop.dump"))
        let reply = try await send(.restore(RestoreOptions()), "shop.dump", O_RDONLY, .toRead)
        harness.presenter.current?.deny()
        guard case .failure(let error) = await reply.value else { return #expect(Bool(false), "It ran") }
        #expect(error.code == .denied && dumps.restored.withLock(\.isEmpty))
        let item = try await logged()
        #expect(item.outcome.title == "Denied" && item.kind == .restore && item.explanation == "You denied it. It didn’t run.")
    }
}
