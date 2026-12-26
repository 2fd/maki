import DBApprovalUI
import DBCore
import DBDrivers
import DBStore
import Foundation

extension AppServices {
    /// The Keychain, the servers and the sensor of this Mac.
    static func live() -> AppServices {
        // One for everybody: sessions only share a tunnel within a factory.
        let sessions = SessionFactory()
        return AppServices(Surroundings(
            vault: KeychainVaultBackend(), sessions: sessions, closeTunnels: sessions.closeTunnels, authenticator: BiometricAuthenticator(),
            folder: AppIdentity.supportDirectory, defaults: .standard,
            commandLineTool: Bundle.main.bundleURL.appending(path: "Contents/Helpers/\(AppIdentity.cliName)", directoryHint: .notDirectory),
            updates: .live()))
    }
}
