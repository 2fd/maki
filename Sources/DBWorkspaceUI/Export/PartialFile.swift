import Foundation
import Synchronization
import System

/// A hidden file next to the chosen one, which takes its name only when it is complete.
///
/// It can be discarded at any moment, also while another task writes to it: the descriptor stays open until this object goes away.
final class PartialFile: Sendable {
    private enum State { case open, inPlace, discarded }

    let url: URL
    let file: FileDescriptor
    private let destination: URL
    private let state = Mutex(State.open)

    init(for destination: URL, permissions: FilePermissions) throws {
        self.destination = destination
        url = destination.deletingLastPathComponent().appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString.prefix(8)).partial")
        do {
            file = try FileDescriptor.open(url.path(percentEncoded: false), .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec, .noFollow], permissions: permissions)
        } catch {
            throw Failure("The file could not be created in “\(destination.deletingLastPathComponent().lastPathComponent)”: \(Self.reason(error)).")
        }
    }

    deinit { try? file.close() }

    func write(_ data: Data) throws {
        do { _ = try data.withUnsafeBytes { try file.writeAll($0) } } catch { throw Failure("The file could not be written: \(Self.reason(error)).") }
    }

    /// Replaces what has that name: whoever chose it already agreed.
    func moveInPlace() throws {
        // Some disks only say here that they are full. The ones that cannot do it are not to blame.
        if fsync(file.rawValue) != 0, errno != EINVAL, errno != ENOTSUP { throw Failure("The file could not be written: \(Self.reason(Errno(rawValue: errno))).") }
        try state.withLock { state in
            guard state == .open else { throw CancellationError() }
            guard rename(url.path(percentEncoded: false), destination.path(percentEncoded: false)) == 0 else {
                throw Failure("The file could not be saved: \(Self.reason(Errno(rawValue: errno))).")
            }
            state = .inPlace
        }
    }

    /// Deletes it, unless it is already in its place.
    func discard() {
        state.withLock { state in
            guard state == .open else { return }
            state = .discarded
            unlink(url.path(percentEncoded: false))
        }
    }

    private static func reason(_ error: any Error) -> String { (error as? Errno)?.description ?? error.localizedDescription }
}
