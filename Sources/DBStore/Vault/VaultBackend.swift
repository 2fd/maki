import Foundation
import Synchronization

/// Where the vault bytes live. Calls may block while macOS asks the user for permission.
public protocol VaultBackend: Sendable {
    /// `nil` only when it is certain that nothing was ever stored. Anything else that prevents reading must throw:
    /// a caller that gets `nil` is free to create a new vault.
    func load() throws -> Data?
    func save(_ data: Data) throws
}

public enum VaultError: Error, Sendable, Hashable {
    /// The user refused, or the Keychain is locked.
    case accessDenied
    /// Written by a newer version of the app.
    case unsupportedVersion(Int)
    case corrupted
    case unavailable(String)
}

extension VaultError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .accessDenied: "macOS did not allow access to your saved connections in the Keychain."
        case .unsupportedVersion: "Your connections were saved by a newer version of the app. Update it to open them."
        case .corrupted: "Your saved connections cannot be read. Nothing was changed in the Keychain."
        case .unavailable(let reason): "The Keychain is not available: \(reason)"
        }
    }
}

/// Keeps the vault in memory, for tests, previews and demos.
public final class InMemoryVaultBackend: VaultBackend {
    private let stored: Mutex<Data?>

    public init(data: Data? = nil) { stored = Mutex(data) }

    public func load() -> Data? { stored.withLock { $0 } }
    public func save(_ data: Data) { stored.withLock { $0 = data } }
}
