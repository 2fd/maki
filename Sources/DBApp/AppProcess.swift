import AppKit
import DBCore
import SwiftUI

/// The whole app, from its first line to the end of the process.
public enum AppProcess {
    @MainActor
    public static func run() {
        // Before the lock: this process waits for it.
        if let update = UpdateHelper.request(in: CommandLine.arguments) { UpdateHelper.run(update) }
        // First of all: a second process must not read the vault, which it could later write with old contents (BLD-5).
        switch InstanceLock.claim(in: AppIdentity.supportDirectory) {
        case .claimed: break
        case .taken:
            NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentity.bundleIdentifier).first { $0 != .current }?.activate()
            exit(0)
        case .failed(let reason):
            Notice(title: "\(AppIdentity.appName) could not open", message: "Its folder cannot be used: \(reason)").runModal()
            exit(1)
        }
        // Whoever creates the shared application decides its class, and SwiftUI takes the one that exists.
        _ = MakiApplication.shared
        MakiApp.main()
    }
}
