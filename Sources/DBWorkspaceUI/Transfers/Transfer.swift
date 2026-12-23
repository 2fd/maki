import DBCore
import Foundation
import Observation
import Synchronization

/// A dump or a restore of the window, from its start until the user dismisses its result (DMP-11, DMP-12).
@MainActor @Observable
final class Transfer: Identifiable {
    enum Kind: Equatable {
        case dump(DumpRequest)
        case restore(DumpInspection, RestoreOptions)
    }

    enum Phase: Equatable {
        case running, stopping
        case finished(DumpReport)
        /// The user stopped it. The report has what a restore did until then, if the server could say it.
        case stopped(DumpReport?)
        case failed(Failure)
    }

    typealias Work = @Sendable (@escaping DumpProgressHandler) async throws -> DumpReport

    nonisolated let id = UUID()
    let kind: Kind
    /// As it was at the start: editing it later changes nothing here.
    let connection: ConnectionConfig
    let database: String
    /// Where the dump goes, or where the restore comes from.
    let url: URL
    /// Of the file of a restore.
    @ObservationIgnored private let size: Int64
    let start = Date.now
    private(set) var phase = Phase.running
    private(set) var progress = DumpProgress()
    private(set) var duration = Duration.zero
    /// Why it failed, as the server or the system said it.
    @ObservationIgnored private var error: (any Error)?
    /// Stopping a restore can leave a part of it behind, so that asks first.
    var isAskingToStop = false
    /// Open tables with changes that are not saved, which were not read again after a restore.
    var staleTabCount = 0

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let onAbandon: () -> Void

    /// How often the window learns about the progress, which may change thousands of times for each second.
    private static let pace = Duration.milliseconds(150)

    /// - Parameter onAbandon: the window is gone, and perhaps the app soon too: what cannot wait for the end of the work.
    init(_ kind: Kind, connection: ConnectionConfig, database: String, url: URL, size: Int64 = 0, onAbandon: @escaping () -> Void = {}) {
        self.kind = kind
        self.connection = connection
        self.database = database
        self.url = url
        self.size = size
        self.onAbandon = onAbandon
    }

    var isRunning: Bool { phase == .running || phase == .stopping }
    var isRestore: Bool { if case .restore = kind { true } else { false } }
    /// A restore that does not end can leave a part of it in the database (DMP-9).
    var mayLeaveChanges: Bool { if case .restore(let inspection, _) = kind { !inspection.isAllOrNothing(in: connection.engine) } else { false } }

    func run(_ body: @escaping Work, onEnd: @escaping @MainActor (Transfer) -> Void) {
        let meter = Meter(), clock = ContinuousClock.now
        // It can take hours, and a Mac that sleeps loses the connection.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: isRestore ? "Restoring a database" : "Dumping a database")
        let watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pace)
                if !Task.isCancelled { show(meter.value) }
            }
        }
        work = Task {
            var result: Result<DumpReport, any Error>
            do { result = .success(try await body(meter.set)) } catch { result = .failure(error) }
            watch.cancel()
            show(meter.value)
            duration = .now - clock
            phase = outcome(of: result)
            isAskingToStop = false
            ProcessInfo.processInfo.endActivity(activity)
            onEnd(self)
        }
    }

    private func show(_ new: DumpProgress) { if new != progress { progress = new } }

    private func outcome(of result: Result<DumpReport, any Error>) -> Phase {
        switch result {
        case .success(let report):
            // One that cannot undo a restore answers with what it did until it was stopped. The ones that read the whole file had already ended.
            return phase == .stopping && isRestore && report.bytes < size ? .stopped(report) : .finished(report)
        case .failure(let error):
            if phase == .stopping, !isRestore { return .stopped(nil) }
            switch error {
            case DBError.cancelled, is CancellationError: return .stopped(nil)
            default:
                self.error = error
                return .failed(Failure(error))
            }
        }
    }

    /// What went wrong, what it left and what is not complete (DMP-4), without the server and the user, which must not stay on the disk (D7).
    var historyMessage: String? {
        var reason: String?
        if case .failed(let failure) = phase {
            // At first it is about the login, and then the server can name itself and the user.
            reason = (error as? DBError).map { ConnectionMask(connection).message(of: $0, isConnecting: !hasStarted) } ?? failure.message
        }
        let notes = warnings.prefix(50).map { ConnectionMask(connection).message(of: .file($0)) }
        let parts = [reason, aftermath].compactMap(\.self) + notes
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Something was read or written.
    var hasStarted: Bool { progress.bytes > 0 || progress.completedObjects > 0 }

    /// Stops it at once if nothing is left behind, or asks.
    func askToStop() { if mayLeaveChanges { isAskingToStop = true } else { stop() } }

    /// The server has to stop too, so this can take a while.
    func stop() {
        guard phase == .running else { return }
        phase = .stopping
        work?.cancel()
    }

    /// Waits until it ended and `onEnd` was called.
    func end() async { await work?.value }

    func abandon() {
        guard isRunning else { return }
        stop()
        onAbandon()
    }
}

/// The last thing that was said about the work.
private final class Meter: Sendable {
    private let state = Mutex(DumpProgress())
    var value: DumpProgress { state.withLock { $0 } }
    @Sendable func set(_ progress: DumpProgress) { state.withLock { $0 = progress } }
}
