import AppKit
import DBCore
import DBUpdate

/// The process that replaces the app (UPD-7). It is this same program with other arguments, because the app cannot be open while it is replaced,
/// and somebody has to open the new one.
///
/// Anybody can start it with arguments of their own. So it only takes a path and a version, checks everything again, and never replaces another
/// app than the one that it is part of.
enum UpdateHelper {
    private static let flag = "--install-update"

    static func start(_ update: PreparedUpdate) throws {
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments(for: update)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func arguments(for update: PreparedUpdate) -> [String] { [flag, update.app.path(percentEncoded: false), update.version.description] }

    /// `nil` when the app was opened to be used.
    static func request(in arguments: [String]) -> PreparedUpdate? {
        guard arguments.count == 4, arguments[1] == flag, let version = ReleaseVersion(arguments[3]) else { return nil }
        let app = URL(filePath: arguments[2], directoryHint: .isDirectory).standardizedFileURL
        // It is deleted at the end, so it cannot be anything.
        guard arguments[2].hasPrefix("/"), app.lastPathComponent == "\(AppIdentity.appName).app" else { return nil }
        return PreparedUpdate(app: app, version: version)
    }

    static func run(_ update: PreparedUpdate) -> Never {
        let installed = Bundle.main.bundleURL.resolvingSymlinksInPath(), folder = AppIdentity.supportDirectory
        guard AppIdentity.channel == .prod, installed != update.app else { exit(2) }
        var replacement: Replacement?
        if let team = Team.ofThisApp(), let current = ReleaseVersion(AppIdentity.version) {
            replacement = Replacement(installed: installed, update: update, team: team, current: current)
        }
        let old = getppid()
        exit(install(replacement, of: update, at: installed, folder: folder, limit: .seconds(60)) { open($0, after: old) } ? 0 : 1)
    }

    /// - Parameters:
    ///   - replacement: `nil` if this app cannot tell who signed it. The user still gets their app back.
    ///   - folder: has the lock of the app.
    ///   - limit: for the app to end. After it, nothing is replaced.
    ///   - open: opens an app and says if it did.
    static func install(_ replacement: Replacement?, of update: PreparedUpdate, at installed: URL, folder: URL, limit: Duration, open: (URL) -> Bool) -> Bool {
        // The lock is the proof that the app ended, and while it is here nobody can open the app that is being replaced, not even `makisql`.
        guard let claim = InstanceLock.wait(in: folder, atMost: limit) else {
            update.discard()
            UpdateReport(folder: folder).write(UpdateError.notReplaced("It did not close in time.").localizedDescription)
            return false
        }
        // `nil` once it was given back.
        var lock: InstanceLock.Claim? = claim
        do {
            guard let replacement else {
                update.discard()
                throw UpdateError.notReplaced("Its own signature could not be read.")
            }
            try replacement.perform {
                lock?.release()
                lock = nil
                if open(installed) { return }
                switch InstanceLock.attempt(in: folder) {
                case .claimed(let claim): lock = claim
                // It is open, whatever macOS said.
                case .taken: return
                case .failed: break
                }
                throw UpdateError.notOpened
            }
            return true
        } catch {
            UpdateReport(folder: folder).write(error.localizedDescription)
            lock?.release()
            _ = open(installed)
            return false
        }
    }

    /// macOS may still believe that the old one is open, and then it opens nothing. So it is asked until there is another process.
    private static func open(_ app: URL, after old: pid_t) -> Bool {
        var isAccepted = false
        for _ in 1...3 {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/open")
            process.arguments = [app.path(percentEncoded: false)]
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            isAccepted = process.terminationStatus == 0
            // The first time, macOS looks at the whole app before it opens it.
            for _ in 0..<(isAccepted ? 100 : 10) {
                if isRunning(besides: [old, getpid()]) { return true }
                usleep(100_000)
            }
        }
        return isAccepted
    }

    private static func isRunning(besides others: Set<pid_t>) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.bundleIdentifier).contains { !others.contains($0.processIdentifier) && !$0.isTerminated }
    }
}
