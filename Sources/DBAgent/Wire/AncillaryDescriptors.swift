import Darwin

/// Descriptors that travel next to the bytes of a Unix socket (`SCM_RIGHTS`).
///
/// Every read of a socket must go through here, also where none is expected. With `recv`, or without enough room, the kernel opens in
/// this process the descriptors that somebody sent and does not say their numbers, so nobody can close them.
enum AncillaryDescriptors {
    // The macros of `<sys/socket.h>` do not exist in Swift. On macOS headers and contents are aligned to 4 bytes.
    private static let headerSize = MemoryLayout<cmsghdr>.size, numberSize = MemoryLayout<Int32>.size
    /// The kernel does not let anyone send more than 254 descriptors at once.
    private static let room = 4_096

    /// Like `send`, with a copy of `file` for the other process. The copy goes with the first byte.
    static func send(_ data: UnsafeRawBufferPointer, with file: Int32, on socket: Int32) -> Int {
        withUnsafeTemporaryAllocation(byteCount: headerSize + numberSize, alignment: MemoryLayout<cmsghdr>.alignment) { control in
            control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(control.count), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
            control.storeBytes(of: file, toByteOffset: headerSize, as: Int32.self)
            return withMessage(UnsafeMutableRawBufferPointer(mutating: data), control) { sendmsg(socket, &$0, 0) }
        }
    }

    /// Like `recv`. `take` owns each descriptor that it gets. Programs that this one starts do not inherit them.
    static func receive(_ buffer: UnsafeMutableRawBufferPointer, on socket: Int32, take: (Int32) -> Void) -> Int {
        withUnsafeTemporaryAllocation(byteCount: room, alignment: MemoryLayout<cmsghdr>.alignment) { control in
            var used = 0
            let count = withMessage(buffer, control) { message in
                let count = recvmsg(socket, &message, 0)
                // After a failure the length is still the one of the whole buffer. At the end of the stream there can be descriptors too.
                if count >= 0 { used = min(Int(message.msg_controllen), control.count) }
                return count
            }
            let code = errno
            for descriptor in descriptors(in: UnsafeRawBufferPointer(rebasing: control[..<used])) {
                _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
                take(descriptor)
            }
            errno = code
            return count
        }
    }

    private static func withMessage(_ data: UnsafeMutableRawBufferPointer, _ control: UnsafeMutableRawBufferPointer, _ body: (inout msghdr) -> Int) -> Int {
        var vector = iovec(iov_base: data.baseAddress, iov_len: data.count)
        return withUnsafeMutablePointer(to: &vector) { vector in
            var message = msghdr()
            message.msg_iov = vector
            message.msg_iovlen = 1
            message.msg_control = control.baseAddress
            message.msg_controllen = socklen_t(control.count)
            return body(&message)
        }
    }

    private static func descriptors(in control: UnsafeRawBufferPointer) -> [Int32] {
        var found: [Int32] = [], start = 0
        while start + headerSize <= control.count {
            let header = control.loadUnaligned(fromByteOffset: start, as: cmsghdr.self), length = Int(header.cmsg_len)
            guard length >= headerSize, start + length <= control.count else { break }
            if header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS {
                for offset in stride(from: start + headerSize, through: start + length - numberSize, by: numberSize) {
                    found.append(control.loadUnaligned(fromByteOffset: offset, as: Int32.self))
                }
            }
            start += (length + 3) & ~3
        }
        return found
    }
}
