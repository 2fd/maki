import AppKit
import DBCore
import DBUpdate

extension Updater.Surroundings {
    /// `nil` in nightly, which has no releases (UPD-9).
    static func live(_ channel: AppIdentity.Channel = AppIdentity.channel) -> Updater.Surroundings? {
        guard channel == .prod, let current = ReleaseVersion(AppIdentity.version) else { return nil }
        let folder = AppIdentity.supportDirectory.appending(path: "updates", directoryHint: .isDirectory)
        return Updater.Surroundings(
            current: current, source: GitHub(), installation: { .current() },
            prepare: { release, installation, onStep in
                guard let team = installation.team else { throw UpdateError.notTrusted }
                return try await UpdatePreparer(source: GitHub(), installed: installation.app, team: team, current: current, folder: folder).prepare(release, onStep: onStep)
            },
            cleanUp: { await UpdatePreparer.cleanUp(folder) }, startHelper: UpdateHelper.start,
            // From the run loop: from a task, the question before quitting would stop all the others of the main actor.
            quit: { RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { NSApplication.shared.terminate(nil) } } },
            openPage: { NSWorkspace.shared.open($0) }, report: UpdateReport(folder: AppIdentity.supportDirectory))
    }
}
