import Foundation

/// The only place that knows how the product is called. Each channel is a separate app: its own name, Keychain item,
/// data folder, socket and CLI, so nightly and prod can be installed and run side by side (BLD-1).
public enum AppIdentity {
    public enum Channel: String, Sendable { case prod, nightly }

    // Decided at compile time so that nothing on disk can point one channel at the data of the other.
    #if NIGHTLY
    public static let channel = Channel.nightly
    public static let appName = "Maki Nightly"
    public static let bundleIdentifier = "dev.frami.maki.nightly"
    public static let cliName = "makisql-nightly"
    #else
    public static let channel = Channel.prod
    public static let appName = "Maki"
    public static let bundleIdentifier = "dev.frami.maki"
    public static let cliName = "makisql"
    #endif
    public static let version = "0.2.0"
    /// On GitHub. Its releases have the updates (UPD-1).
    public static let repository = "2fd/maki"

    /// `~/Library/Application Support/<bundle identifier>`
    public static var supportDirectory: URL {
        URL.applicationSupportDirectory.appending(path: bundleIdentifier, directoryHint: .isDirectory)
    }
    public static var agentSocketPath: String { supportDirectory.appending(path: "agent.sock").path(percentEncoded: false) }
}
