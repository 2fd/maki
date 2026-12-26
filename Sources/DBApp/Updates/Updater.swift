import DBApprovalUI
import DBStore
import DBUpdate
import Foundation
import Observation

/// Looks for new versions, and installs one when the user says so (UPD-1…UPD-9). Only the prod channel has one.
@MainActor @Observable
final class Updater {
    /// What is outside of the process. `live` has the real one.
    struct Surroundings {
        var current: ReleaseVersion
        var source: any ReleaseSource
        var installation: @Sendable () -> Installation
        var prepare: @Sendable (Release, Installation, @escaping @Sendable (UpdatePreparer.Step) -> Void) async throws -> PreparedUpdate
        /// What a crash left of the last time.
        var cleanUp: @Sendable () async -> Void
        /// Starts the process that replaces the app when this one ended.
        var startHelper: (PreparedUpdate) throws -> Void
        /// The same way as ⌘Q. It must not wait for the answer.
        var quit: () -> Void
        var openPage: (URL) -> Void
        /// Where the process that replaces the app says what went wrong.
        var report: UpdateReport
        var interval = Duration.seconds(24 * 3600)
        /// After a failure: at login there may be no network yet.
        var retry = Duration.seconds(3600)
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available
        case preparing(UpdatePreparer.Step)
        /// Ready. The app asks what it always asks before it quits.
        case quitting
        case failed(String, Attempt)
    }

    enum Attempt: Equatable { case check, install }

    private(set) var phase = Phase.idle
    /// Newer than this one.
    private(set) var release: Release?
    /// Why the user has to install it by hand.
    private(set) var obstacle: Installation.Obstacle?
    private(set) var isBannerDismissed = false

    let current: ReleaseVersion
    @ObservationIgnored private let surroundings: Surroundings
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let lock: AppLock
    @ObservationIgnored private let show: () -> Void
    @ObservationIgnored private var installation: Installation?
    @ObservationIgnored private var cleaning: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var rounds: Task<Void, Never>?
    /// Of the user: a check or an installation.
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var prepared: PreparedUpdate?

    /// - Parameter show: opens the window of the updates, or leaves it for when the app is unlocked.
    init(_ surroundings: Surroundings, settings: AppSettings, lock: AppLock, show: @escaping () -> Void) {
        (current, self.surroundings, self.settings, self.lock, self.show) = (surroundings.current, surroundings, settings, lock, show)
    }

    var isBusy: Bool {
        switch phase {
        case .preparing, .quitting: true
        case .idle, .checking, .upToDate, .available, .failed: false
        }
    }

    /// The version to announce in the connections window.
    var announced: ReleaseVersion? { isBannerDismissed || isBusy ? nil : release?.version }

    // MARK: Life

    func start() {
        // The user asked for that update, so its window may open. Nothing else opens it by itself.
        if let problem = surroundings.report.take() {
            phase = .failed(problem, .install)
            show()
        }
        let cleaning = Task { [cleanUp = surroundings.cleanUp] in await cleanUp() }
        self.cleaning = cleaning
        following = Task { [weak self, settings] in
            await cleaning.value
            for await isOn in Observations({ settings.checksForUpdates }) {
                guard let self, !Task.isCancelled else { return }
                rounds?.cancel()
                rounds = isOn ? Task { [weak self] in await self?.checkRegularly() } : nil
            }
        }
    }

    /// Returns when nothing of the updates is running or mounted. What waits for the end of the app stays.
    func stop() async {
        following?.cancel()
        rounds?.cancel()
        work?.cancel()
        await work?.value
    }

    // MARK: Check

    private func checkRegularly() async {
        while !Task.isCancelled {
            var wait = surroundings.interval
            // Silent (UPD-3): the user did not ask for it.
            do { try await look() } catch { wait = surroundings.retry }
            do { try await Task.sleep(for: wait) } catch { return }
        }
    }

    /// From the menu. What it finds is in the window.
    func checkNow() {
        show()
        guard !isBusy else { return }
        // The update is known, so there is nothing to ask GitHub.
        guard release == nil else { phase = .available; return }
        phase = .checking
        work?.cancel()
        work = Task {
            do {
                try await look()
                if phase == .checking { phase = .upToDate }
            } catch {
                // After a cancelled one there may be another, which has the same phase.
                if phase == .checking, !Task.isCancelled { phase = .failed(error.localizedDescription, .check) }
            }
        }
    }

    private func look() async throws {
        let found = try await surroundings.source.newest(after: current)
        var installation: Installation?
        if found != nil { installation = await Task.detached { [surroundings = surroundings.installation] in surroundings() }.value }
        try Task.checkCancellation()
        // Not under the feet of an installation.
        guard !isBusy else { return }
        if found?.version != release?.version { isBannerDismissed = false }
        (release, self.installation, obstacle) = (found, installation, installation?.obstacle)
        switch phase {
        case .idle, .upToDate, .checking: if found != nil { phase = .available }
        case .available: if found == nil { phase = .idle }
        case .preparing, .quitting, .failed: break
        }
    }

    // MARK: Install

    func install() {
        guard let release, let installation, obstacle == nil, !isBusy else { return }
        phase = .preparing(.downloading(0))
        // Only the last step matters, and in order.
        let (steps, continuation) = AsyncStream.makeStream(of: UpdatePreparer.Step.self, bufferingPolicy: .bufferingNewest(1))
        let progress = Task { [weak self] in
            for await step in steps { if let self, case .preparing = phase { phase = .preparing(step) } }
        }
        work = Task { [prepare = surroundings.prepare] in
            var update: PreparedUpdate?
            do {
                // It deletes in the folder where this writes.
                await cleaning?.value
                update = try await prepare(release, installation) { continuation.yield($0) }
                continuation.finish()
                await progress.value
                // The question about unsaved work has to be in sight, and nothing may ask for the finger by itself (LOCK-3, LOCK-4).
                for await isHidden in Observations({ [lock] in lock.isContentHidden }) where !isHidden { break }
                try Task.checkCancellation()
                prepared = update
                phase = .quitting
                surroundings.quit()
            } catch {
                continuation.finish()
                update?.discard()
                phase = Task.isCancelled ? .available : .failed(error.localizedDescription, .install)
            }
        }
    }

    func cancel() {
        if phase == .checking { phase = .idle }
        work?.cancel()
        quitWasCancelled()
    }

    /// The user decided to stay, so nothing is replaced (UPD-4).
    func quitWasCancelled() {
        guard let prepared else { return }
        self.prepared = nil
        phase = .available
        prepared.discard()
    }

    /// The last thing before the app closes its sessions. False if there was an update to install and it could not even begin: then the app
    /// stays open to say it.
    func willQuit() -> Bool {
        guard let prepared else { return true }
        self.prepared = nil
        do {
            try surroundings.startHelper(prepared)
            return true
        } catch {
            prepared.discard()
            phase = .failed(error.localizedDescription, .install)
            return false
        }
    }

    // MARK: Window

    func tryAgain() {
        guard case .failed(_, let attempt) = phase else { return }
        phase = release == nil ? .idle : .available
        // After an update that failed when the app was closed, this one does not know yet which one it was.
        if attempt == .install, release != nil { install() } else { checkNow() }
    }

    func openPage() { surroundings.openPage(release?.page ?? Release.pages) }
    func dismissBanner() { isBannerDismissed = true }
}
