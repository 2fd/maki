import DBCore
import Darwin
import Foundation
import Synchronization
import System

/// What dumps and restores need that statements do not: a file, a format, and a private copy of what is restored (D11, DMP-6, DMP-13).
/// The broker calls it at the right moments, and keeps the rules that are the same for every request.
struct TransferDesk: Sendable {
    enum Work: Sendable {
        case dump(RequestFile)
        case restore(PrivateCopy, Place)
    }

    /// How often the requester hears about what runs.
    struct Pace: Sendable {
        var news = Duration.milliseconds(500)
        /// Without news too, so that a slow server can be told from an app that hangs.
        var heartbeat = Duration.seconds(10)
    }

    /// Each restore that waits or runs has a copy of its file, and anybody can send them.
    static let maximumRestores = 4
    /// Of an app that says something every `Pace.heartbeat`.
    private static let silence = Duration.seconds(60)
    private static let availabilityLimit = Duration.seconds(30)

    let dumps: any DumpProviding
    let copies: PrivateCopies
    var pace = Pace()
    private let places = Places(count: maximumRestores)

    init(dumps: any DumpProviding, copies: PrivateCopies, pace: Pace = Pace()) {
        self.dumps = dumps
        self.copies = copies
        self.pace = pace
    }

    // MARK: Before the user is asked

    func planDump(_ job: AgentJob, of connection: ConnectionConfig, to file: RequestFile, _ operation: inout AgentOperation) async throws(Refusal) -> RequestPlan {
        guard case .dump(let format, let names, let content) = job.operation else { throw .blocked(.malformedRequest, "It is not a dump.") }
        let database = try TransferChecks.database(for: job, on: connection)
        let request = try TransferChecks.dump(format: format, objects: names, content: content, of: connection, database: database)
        operation = .dump(request, path: file.path)
        let config = TransferChecks.config(connection, database: database)
        try await checkAvailability { [dumps] in await dumps.availability(of: request.format, for: config) }
        return RequestPlan(database: database, assessment: TransferChecks.assess(request), transfer: .dump(file))
    }

    /// Nothing is copied before the access of the connection allows the restore. When it returns, the user can see what the file has.
    func planRestore(_ job: AgentJob, into connection: ConnectionConfig, from file: RequestFile, _ operation: inout AgentOperation,
                     _ progress: AgentBroker.Progress) async throws(Refusal) -> RequestPlan {
        guard case .restore(let options) = job.operation else { throw .blocked(.malformedRequest, "It is not a restore.") }
        guard connection.agentAccess.canChange else {
            throw .blocked(.blockedByPolicy, "Agents can only read from this connection, and nothing was restored.", reasons: ["A restore writes data."])
        }
        guard connection.agentAccess.delete != .deny else {
            throw .blocked(.blockedByPolicy, "Agents cannot delete in this connection, and nothing was restored.", reasons: ["A restore runs everything in the file, which can delete data."])
        }
        let database = try TransferChecks.database(for: job, on: connection)
        guard let place = places.take() else { throw .denied(.queueFull) }

        // For a disk that is slow, or in another Mac.
        let limit = Duration.seconds(60 + min(file.size, PrivateCopies.maximumBytes) / 10_000_000)
        try await AgentBroker.report(.readingFile, limit * 2, progress)
        let copy = try await reading(within: limit) { [copies] in try await copies.copy(file.file) }
        let inspection = try await reading(within: limit) { [dumps] in try await dumps.inspect(copy.file) }
        let source = RestoreSource(path: file.path, size: copy.size, contents: .init(sha256: copy.sha256, inspection: TransferChecks.shortened(inspection)))
        operation = .restore(source, options: options)
        try TransferChecks.check(inspection, options, for: connection)
        // The app itself runs the statements of an SQL file (DMP-10), and what may be missing is a tool of PostgreSQL.
        if inspection.format != .sql {
            let config = TransferChecks.config(connection, database: database)
            try await checkAvailability { [dumps] in await dumps.availability(restoring: copy.file, for: config) }
        }
        return RequestPlan(database: database, assessment: TransferChecks.assess(inspection, options), transfer: .restore(copy, place))
    }

    private func reading<Value: Sendable>(within limit: Duration, _ body: @escaping @Sendable () async throws -> Value) async throws(Refusal) -> Value {
        do { return try await withDeadline(limit, body) } catch {
            guard !Task.isCancelled else { throw .denied(.requesterDisconnected) }
            let reason = switch error {
            case is DeadlineExceeded: "The file takes too long to read."
            case let error as DBError: Refusal.cut(error.localizedDescription)
            default: "The file could not be read."
            }
            throw .blocked(.invalidFile, reason)
        }
    }

    private func checkAvailability(_ check: @escaping @Sendable () async -> DumpAvailability) async throws(Refusal) {
        let availability = try? await withDeadline(Self.availabilityLimit, check)
        guard !Task.isCancelled else { throw .denied(.requesterDisconnected) }
        switch availability {
        case .available: return
        case .unavailable(let reason): throw .blocked(.unsupported, Refusal.cut(reason))
        case nil: throw .blocked(.unsupported, "\(AppIdentity.appName) could not find out in time if it can do it.")
        }
    }

    // MARK: After the approval

    /// The approved request, and nothing else, decides what is done. `work` only has the files.
    func run(_ request: ApprovalRequest, _ work: Work, timeout: Duration?, _ stop: StopMark, _ progress: @escaping AgentBroker.Progress) async throws(Refusal) -> AgentTransfer {
        let config = TransferChecks.config(request.connection, database: request.database)
        switch (request.operation, work) {
        case (.dump(let dump?, let path), .dump(let file)):
            guard await file.isUnchanged() else {
                throw .failed(AgentError(.invalidFile, "The file was moved, deleted or written while the request waited. Nothing was dumped."))
            }
            do throws(Refusal) {
                let report = try await follow(request, timeout, stop, progress) { [dumps] in
                    lseek(file.file.rawValue, 0, SEEK_SET)
                    return try await dumps.dump(dump, of: config, to: file.file, progress: $0)
                }
                return Self.transfer(report, path: path, format: dump.format)
            } catch {
                await file.empty()
                throw error
            }
        case (.restore(let source, let options), .restore(let copy, _)) where source.contents?.sha256 == copy.sha256:
            let report = try await follow(request, timeout, stop, progress, size: copy.size) { [dumps] in
                lseek(copy.file.rawValue, 0, SEEK_SET)
                return try await dumps.restore(copy.file, into: config, options: options, progress: $0)
            }
            return Self.transfer(report, path: source.path, format: source.contents?.inspection.format ?? .sql)
        default:
            throw .denied(.approvalMismatch)
        }
    }

    private static func transfer(_ report: DumpReport, path: String, format: DumpFormat) -> AgentTransfer {
        AgentTransfer(path: path, format: format, bytes: report.bytes, objects: report.objects, items: report.items, warnings: ResultTrimmer.shortNotices(report.warnings))
    }

    private enum Event: Sendable {
        case ended(Result<DumpReport, any Error>)
        case nobodyListens
    }

    /// Does the work and says how it goes. If the requester does not listen any more, the work stops.
    /// - Parameter size: of the file of a restore.
    private func follow(_ request: ApprovalRequest, _ timeout: Duration?, _ stop: StopMark, _ progress: @escaping AgentBroker.Progress, size: Int64 = 0,
                        _ work: @escaping @Sendable (@escaping DumpProgressHandler) async throws -> DumpReport) async throws(Refusal) -> DumpReport {
        try await AgentBroker.report(.running, Self.silence, progress)
        let meter = Meter()
        let (result, isHeard): (Result<DumpReport, any Error>, Bool) = await withTaskGroup(of: Event.self) { group in
            group.addTask {
                do {
                    guard let timeout else { return .ended(.success(try await work(meter.set))) }
                    return .ended(.success(try await withDeadline(timeout) { try await work(meter.set) }))
                } catch { return .ended(.failure(error)) }
            }
            group.addTask { [self] in
                await tell(meter, progress)
                return .nobodyListens
            }
            var isHeard = true
            for await event in group {
                // The server has to stop before anything else happens, so the work is always waited for.
                group.cancelAll()
                switch event {
                case .ended(let result): return (result, isHeard)
                case .nobodyListens: isHeard = false
                }
            }
            return (.failure(CancellationError()), isHeard)
        }
        // The user stops it in the same way as a requester that leaves, but then the requester is still there.
        let isStopped = stop.isSet, isHeardYet = isStopped || (isHeard && !Task.isCancelled), report: DumpReport
        do { report = try result.get() } catch {
            throw .transferring(error, of: request, progress: meter.value, timeout: timeout, isHeard: isHeardYet, isStopped: isStopped).noticing(error)
        }
        guard report.bytes >= size else {
            // It was stopped, and it knows what it did until then, which is not everything that was approved.
            let cause: any Error = isHeardYet && !isStopped ? DeadlineExceeded() : CancellationError(), notes = ResultTrimmer.shortNotices(report.warnings)
            var refusal = Refusal.transferring(cause, of: request, progress: meter.value, timeout: timeout, isHeard: isHeardYet, isStopped: isStopped)
            refusal.error.reasons = notes
            refusal.stop?.notes = notes
            throw refusal
        }
        return report
    }

    /// Returns when the requester left, or the task was cancelled.
    private func tell(_ meter: Meter, _ progress: AgentBroker.Progress) async {
        var told: DumpProgress?, silent = Duration.zero
        while (try? await Task.sleep(for: pace.news)) != nil {
            let current = TransferChecks.shortened(meter.value)
            silent += pace.news
            guard current != told || silent >= pace.heartbeat else { continue }
            do { try await progress(.transferring(current), Self.silence) } catch { return }
            (told, silent) = (current, .zero)
        }
    }
}

/// The last thing that was said about a dump, which may say it thousands of times for each second.
private final class Meter: Sendable {
    private let state = Mutex(DumpProgress())
    var value: DumpProgress { state.withLock { $0 } }
    @Sendable func set(_ progress: DumpProgress) { state.withLock { $0 = progress } }
}

/// A fixed number of places. Each one is free again when whoever took it goes away.
final class Places: Sendable {
    private let free: Mutex<Int>
    init(count: Int) { free = Mutex(count) }

    /// `nil` when there are none.
    func take() -> Place? {
        free.withLock { free in
            guard free > 0 else { return nil }
            free -= 1
            return Place(self)
        }
    }

    fileprivate func giveBack() { free.withLock { $0 += 1 } }
}

final class Place: Sendable {
    private let owner: Places
    fileprivate init(_ owner: Places) { self.owner = owner }
    deinit { owner.giveBack() }
}
