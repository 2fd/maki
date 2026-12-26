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

    /// The lock while it is held here.
    struct Claim {
        fileprivate let descriptor: Int32
        /// Call it once: the number may belong to another file later.
        func release() { close(descriptor) }
    }

    enum Attempt {
        case claimed(Claim)
        case taken
        case failed(String)
    }

    /// The lock belongs to the open file, so the descriptor is left open on purpose: it goes away with the process, however it ends.
    static func claim(in folder: URL) -> Outcome {
        switch attempt(in: folder) {
        case .claimed: .claimed
        case .taken: .taken
        case .failed(let reason): .failed(reason)
        }
    }

    static func attempt(in folder: URL) -> Attempt {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failed(error.localizedDescription)
        }
        // Without O_CLOEXEC an `ssh` that outlives the app would keep the lock.
        let descriptor = open(folder.appending(path: "instance.lock").path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return .failed(String(cString: strerror(errno))) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) != 0 else { return .claimed(Claim(descriptor: descriptor)) }
        let code = errno
        close(descriptor)
        return code == EWOULDBLOCK ? .taken : .failed(String(cString: strerror(code)))
    }

    /// Blocks until the process that has it ends (UPD-7). `nil` if it did not in time.
    static func wait(in folder: URL, atMost limit: Duration) -> Claim? {
        let deadline = ContinuousClock.now + limit
        while true {
            if case .claimed(let claim) = attempt(in: folder) { return claim }
            guard ContinuousClock.now < deadline else { return nil }
            usleep(20_000)
        }
    }
}
