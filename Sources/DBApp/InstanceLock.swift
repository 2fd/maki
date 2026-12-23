import Darwin
import Foundation

/// Lets only one process of each channel run (BLD-5). LaunchServices already tries, but it does not see an app that was started
/// from a terminal, or a copy in another folder.
enum InstanceLock {
    enum Outcome: Equatable {
        case claimed
        /// Another process has it.
        case taken
        case failed(String)
    }

    /// The lock belongs to the open file, so the descriptor is left open on purpose: it goes away with the process, however it ends.
    static func claim(in folder: URL) -> Outcome {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failed(error.localizedDescription)
        }
        // Without O_CLOEXEC an `ssh` that outlives the app would keep the lock.
        let descriptor = open(folder.appending(path: "instance.lock").path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return .failed(String(cString: strerror(errno))) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return .claimed }
        let code = errno
        close(descriptor)
        return code == EWOULDBLOCK ? .taken : .failed(String(cString: strerror(code)))
    }
}
