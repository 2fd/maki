import DBCore
import Dispatch
import Foundation

/// All connections and the security-relevant settings, stored together so that no other process can edit them (D7).
///
/// The backend is read once and the contents stay in memory, because each read may make macOS ask for a password (BLD-5).
/// Every change is applied to contents that were read successfully, so a vault that cannot be read is never overwritten.
///
/// Use one instance per process, and one process per channel: another writer would not be noticed.
public actor ConnectionVault {
    struct Contents: Sendable, Equatable {
        var connections: [ConnectionConfig] = []
        var settings: [String: Data] = [:]
    }

    struct Snapshot: Sendable {
        var connections: [ConnectionConfig]
        /// Grows with every snapshot, so that a late snapshot is never mistaken for the newest one.
        var revision: Int
    }

    private struct Header: Decodable { var version: Int }
    private struct Payload: Codable {
        var version: Int
        var connections: [ConnectionConfig]
        var settings: [String: Data]
    }
    private static let currentVersion = 1

    private let backend: any VaultBackend
    private var revision = 0
    /// `nil` until a stored vault was read or written. Failures and a missing item are not remembered: the next call tries again.
    private var cached: Contents?
    // The backend may block for as long as a Keychain prompt is open, which must not take a thread of the shared pool.
    private let queue = DispatchSerialQueue(label: "\(AppIdentity.bundleIdentifier).vault", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public init(backend: any VaultBackend = KeychainVaultBackend()) { self.backend = backend }

    public func connections() throws -> [ConnectionConfig] { try read().connections }

    /// Opaque value stored by another module, e.g. the agent policy.
    public func setting(_ key: String) throws -> Data? { try read().settings[key] }

    /// `nil` removes the setting. Asking the user before relaxing a policy is up to the caller (SEC-2).
    public func setSetting(_ value: Data?, for key: String) throws {
        try change { $0.settings[key] = value }
    }

    func snapshot() throws -> Snapshot { makeSnapshot(try read()) }

    @discardableResult
    func change(_ body: @Sendable (inout Contents) throws -> Void) throws -> Snapshot {
        let stored = try read()
        var contents = stored
        try body(&contents)
        if contents != stored { try write(contents) }
        return makeSnapshot(contents)
    }

    private func makeSnapshot(_ contents: Contents) -> Snapshot {
        revision += 1
        return Snapshot(connections: contents.connections, revision: revision)
    }

    private func read() throws -> Contents {
        if let cached { return cached }
        guard let data = try backendCall({ try backend.load() }) else { return Contents() }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= 1 else { throw VaultError.corrupted }
        guard header.version <= Self.currentVersion else { throw VaultError.unsupportedVersion(header.version) }
        guard let payload = try? decoder.decode(Payload.self, from: data),
              payload.connections.allSatisfy({ !$0.hosts.isEmpty }) else { throw VaultError.corrupted }
        let contents = Contents(connections: payload.connections, settings: payload.settings)
        cached = contents
        return contents
    }

    private func write(_ contents: Contents) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = Payload(version: Self.currentVersion, connections: contents.connections, settings: contents.settings)
        let data: Data
        do { data = try encoder.encode(payload) } catch { throw VaultError.unavailable("the connections could not be encoded") }
        try backendCall { try backend.save(data) }
        cached = contents
    }

    private func backendCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as VaultError { throw error } catch { throw VaultError.unavailable(error.localizedDescription) }
    }
}
