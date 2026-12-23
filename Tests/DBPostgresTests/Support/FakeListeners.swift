@testable import DBPostgres
import Darwin
import DBCore
import Foundation

/// In a sandbox no Unix socket can listen, so a real tool comes through TCP. The kernel says whose the connection is here too.
final class LoopbackListener: ToolListener {
    let host = "127.0.0.1"
    let port: Int
    private let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        self.descriptor = descriptor
        var address = Self.address(port: 0), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                Darwin.bind(descriptor, pointer, length) == 0 && listen(descriptor, 8) == 0 && getsockname(descriptor, pointer, &length) == 0
            }
        }
        guard isListening else { throw TestFailure("the loopback listener cannot listen") }
        port = Int(UInt16(bigEndian: address.sin_port))
        LocalSocket.configure(descriptor)
    }

    deinit { Darwin.close(descriptor) }

    private static func address(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    func accept() async throws -> (socket: LocalSocket, process: pid_t?) {
        while true {
            var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(descriptor, $0, &length) }
            }
            if client >= 0 { return (LocalSocket(client), Self.owner(ofPort: address.sin_port)) }
            guard errno == EAGAIN else { throw TestFailure("accept: \(errno)") }
            try await LocalSocket.wait(for: .read, on: descriptor)
        }
    }

    func close() {}

    /// The child of this process that has the port, in network order.
    private static func owner(ofPort port: in_port_t) -> pid_t? {
        var children = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(getpid(), &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        return children.prefix(max(0, Int(count))).first { process in
            var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
            let stride = MemoryLayout<proc_fdinfo>.stride
            let size = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            return descriptors.prefix(max(0, Int(size)) / stride).contains { descriptor in
                var info = socket_fdinfo()
                let expected = Int32(MemoryLayout<socket_fdinfo>.size)
                guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET),
                      proc_pidfdinfo(process, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, expected) == expected, info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
                return in_port_t(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport) == port
            }
        }
    }
}

/// Connections made by the test itself, with the process that it wants to be.
final class PairListener: ToolListener {
    let host = "/private/tmp/fake"
    let port = 5432
    private let arrivals: AsyncStream<(LocalSocket, pid_t?)>
    private let door: AsyncStream<(LocalSocket, pid_t?)>.Continuation

    init() { (arrivals, door) = AsyncStream.makeStream() }

    /// The end of the client.
    func connect(as process: pid_t?) throws -> LocalSocket {
        let (client, server) = try Self.pair()
        guard case .enqueued = door.yield((server, process)) else { throw TestFailure("the listener is closed") }
        return client
    }

    static func pair() throws -> (LocalSocket, LocalSocket) {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw TestFailure("socketpair: \(errno)") }
        return (LocalSocket(ends[0]), LocalSocket(ends[1]))
    }

    func accept() async throws -> (socket: LocalSocket, process: pid_t?) {
        for await (socket, process) in arrivals { return (socket, process) }
        throw TestFailure("the listener is closed")
    }

    func close() { door.finish() }
}

extension FakePostgres {
    /// A sandbox may forbid it.
    static let canListenAtASocket: Bool = {
        let path = "\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/p\(UInt32.random(in: 0...UInt32.max))"
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { Darwin.close(descriptor); unlink(path) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } == 0
        }
    }()
}
