import DBCore
import Foundation
import Synchronization

/// The text of one query tab, as the user left it.
struct QueryDraft: Codable, Equatable, Sendable {
    var text: String
    /// UTF-16 offsets.
    var cursor = 0
    var selectionLength = 0
    /// The saved query that it edits.
    var savedID: UUID?
    /// It came from the history with parts removed, and nobody has completed it yet.
    var isCut = false
    /// Its tab was in front.
    var isSelected = false
}

/// Keeps the query tabs of each connection between two uses of its window, in a file that only the user can read.
///
/// The text is stored as it was written, also with secrets: it is work in progress and not a record of what ran.
public final class DraftStore: Sendable {
    private struct Contents: Codable {
        static let currentVersion = 1
        var version = currentVersion
        var drafts: [QueryDraft]
    }

    /// The file is there, but not in a form that this version of the app can read.
    struct Unreadable: Error {}

    /// Drafts are small. A larger file is not one of ours.
    private static let maximumFileSize = 64 << 20

    private let folder: URL
    private struct State {
        var lastRevision = 0
        /// The newest one in each file: two writes can finish in any order.
        var written: [UUID: Int] = [:]
        /// Their files have something that nobody has seen, so they are moved aside and never replaced.
        var unreadable: Set<UUID> = []
    }
    private let state = Mutex(State())

    public init(folder: URL = AppIdentity.supportDirectory.appending(path: "drafts", directoryHint: .isDirectory)) { self.folder = folder }

    /// For when a connection is deleted.
    public func delete(connectionID: UUID) {
        state.withLock { state in
            state.unreadable.remove(connectionID)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            for name in names where name.hasPrefix(connectionID.uuidString) { unlink(folder.appending(path: name).path(percentEncoded: false)) }
        }
    }

    /// Empty if there is no file. Throws `Unreadable` if there is one, and then `save` leaves its content alone.
    func drafts(for connectionID: UUID) throws -> [QueryDraft] {
        try state.withLock { state in
            do {
                let found = try read(path(of: connectionID))
                state.unreadable.remove(connectionID)
                return found
            } catch {
                state.unreadable.insert(connectionID)
                throw Unreadable()
            }
        }
    }

    private func read(_ path: String) throws -> [QueryDraft] {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            guard errno == ENOENT else { throw Self.failure }
            return []
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let data = try file.read(upToCount: Self.maximumFileSize) else { throw Unreadable() }
        let contents = try JSONDecoder().decode(Contents.self, from: data)
        // A newer version can have more to say, and writing this one again would lose it.
        guard contents.version <= Contents.currentVersion else { throw Unreadable() }
        return contents.drafts
    }

    /// A number for the drafts as they are now. An older one never replaces a newer one.
    func nextRevision() -> Int {
        state.withLock { state in
            state.lastRevision += 1
            return state.lastRevision
        }
    }

    func save(_ drafts: [QueryDraft], for connectionID: UUID, revision: Int) throws {
        try state.withLock { state in
            guard revision > state.written[connectionID] ?? 0 else { return }
            let path = path(of: connectionID)
            if state.unreadable.contains(connectionID) {
                // Without anything to write, the file can wait there for an app that understands it.
                guard !drafts.isEmpty else { return }
                try setAside(path)
                state.unreadable.remove(connectionID)
            }
            if drafts.isEmpty {
                guard unlink(path) == 0 || errno == ENOENT else { throw Self.failure }
            } else {
                try write(JSONEncoder().encode(Contents(drafts: drafts)), to: path)
            }
            state.written[connectionID] = revision
        }
    }

    private func setAside(_ path: String) throws {
        // One that was set aside before keeps its name.
        guard renamex_np(path, "\(path).unreadable-\(UUID().uuidString.prefix(8))", UInt32(RENAME_EXCL)) == 0 || errno == ENOENT else { throw Self.failure }
    }

    private func path(of connectionID: UUID) -> String { folder.appending(path: "\(connectionID.uuidString).json").path(percentEncoded: false) }

    /// Complete or not at all, so that a crash in the middle leaves the old drafts.
    private func write(_ data: Data, to path: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let partial = "\(path).partial"
        guard unlink(partial) == 0 || errno == ENOENT else { throw Self.failure }
        let descriptor = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.failure }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            guard rename(partial, path) == 0 else { throw Self.failure }
        } catch {
            unlink(partial)
            throw error
        }
    }

    private static var failure: Failure { Failure("The open queries could not be stored: \(String(cString: strerror(errno))).") }
}
