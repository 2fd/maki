import CryptoKit
import DBCore
import Foundation

/// What a window knew about its server the last time.
public struct SchemaSnapshot: Codable, Equatable, Sendable {
    /// The one where the session starts.
    public var database: String?
    public var databases: [String]
    public var schemas: [String]
    /// The one that was in use, and its objects.
    public var schema: String?
    public var objects: [ObjectInfo]

    public init(database: String?, databases: [String], schemas: [String], schema: String?, objects: [ObjectInfo]) {
        self.database = database
        self.databases = databases
        self.schemas = schemas
        self.schema = schema
        self.objects = objects
    }
}

/// Keeps the last schema of each connection on the disk, encrypted with a key that is in the vault (WIN-8).
///
/// It is only a copy of what the server says, so nothing here fails: without the key there is no cache, and what the key does not
/// open is deleted.
public actor SchemaCache {
    static let settingKey = "schemaCacheKey"

    private struct Contents: Codable {
        /// Says if the connection still goes to the same place, without saying which one.
        var place: Data
        var snapshot: SchemaSnapshot
    }

    private let vault: ConnectionVault
    private let folder: URL
    /// After a refusal, asking again would open another dialog of the Keychain.
    private var isUnavailable = false
    /// A window that was closing can still have something to save.
    private var deleted: Set<UUID> = []

    public init(vault: ConnectionVault, folder: URL) {
        self.vault = vault
        self.folder = folder
    }

    /// `nil` if there is none, or if it is of another place or user than the ones that the connection has now.
    public func snapshot(of connection: ConnectionConfig) async -> SchemaSnapshot? {
        guard let key = await key(), let sealed = try? Data(contentsOf: file(of: connection.id)) else { return nil }
        let data: Data
        do {
            data = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key, authenticating: Self.label(connection.id))
        } catch {
            deleteEverything()
            return nil
        }
        guard let contents = try? JSONDecoder().decode(Contents.self, from: data), contents.place == Self.place(of: connection, key: key) else { return nil }
        return contents.snapshot
    }

    public func save(_ snapshot: SchemaSnapshot, of connection: ConnectionConfig) async {
        guard let key = await key(), !deleted.contains(connection.id), let place = Self.place(of: connection, key: key),
              let data = try? JSONEncoder().encode(Contents(place: place, snapshot: snapshot)),
              let sealed = try? AES.GCM.seal(data, using: key, authenticating: Self.label(connection.id)).combined else { return }
        write(sealed, to: file(of: connection.id))
    }

    /// For when a connection is deleted. Nothing is saved for it after this.
    public func delete(connectionID: UUID) {
        deleted.insert(connectionID)
        try? FileManager.default.removeItem(at: file(of: connectionID))
    }

    // MARK: -

    private func key() async -> SymmetricKey? {
        guard !isUnavailable else { return nil }
        do {
            let (key, isNew) = try await vault.setting(Self.settingKey) { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
            // Whatever is there was encrypted with one that is lost.
            if isNew { deleteEverything() }
            return SymmetricKey(data: key)
        } catch {
            isUnavailable = true
            return nil
        }
    }

    private func deleteEverything() { try? FileManager.default.removeItem(at: folder) }

    private func file(of id: UUID) -> URL { folder.appending(path: id.uuidString, directoryHint: .notDirectory) }

    /// So that the file of a connection does not pass for the one of another.
    private static func label(_ id: UUID) -> Data { Data(id.uuidString.utf8) }

    /// Another user can see other tables.
    private static func place(of connection: ConnectionConfig, key: SymmetricKey) -> Data? {
        let known = connection.withoutFileMark
        var place = ConnectionConfig(id: known.id, name: "", engine: known.engine, hosts: [HostPort(host: "", port: 0)], username: known.username)
        place.takeTarget(of: known)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(place)).map { Data(HMAC<SHA256>.authenticationCode(for: $0, using: key)) }
    }

    /// Complete or not at all: half a file would look like one of another key.
    private func write(_ data: Data, to file: URL) {
        let path = file.path(percentEncoded: false), partial = "\(path).partial"
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            unlink(partial)
            let descriptor = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            if rename(partial, path) != 0 { unlink(partial) }
        } catch { unlink(partial) }
    }
}
