import Darwin

/// Calls that need the C form of a socket path. They return -1 and set `errno` like the ones they wrap.
enum SocketAddress {
    /// One byte is for the zero at the end.
    static let maximumPath = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    static func isValid(_ path: String) -> Bool { !path.isEmpty && path.utf8.count <= maximumPath && !path.utf8.contains(0) }

    static func bind(_ descriptor: Int32, to path: String) -> Int32 { with(path) { Darwin.bind(descriptor, $0, $1) } }

    static func connect(_ descriptor: Int32, to path: String) -> Int32 { with(path) { Darwin.connect(descriptor, $0, $1) } }

    private static func with(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        guard isValid(path) else {
            errno = ENAMETOOLONG
            return -1
        }
        var address = sockaddr_un()
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }
}
