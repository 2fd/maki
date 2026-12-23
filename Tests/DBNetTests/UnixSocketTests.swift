import DBCore
import DBNet
import Foundation
import Testing

/// A listener of the system at a path. `nil` where the sandbox does not let one be made.
private final class SocketServer: Sendable {
    let path: String
    private let descriptor: Int32

    init?() {
        let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        path = (base as NSString).appendingPathComponent("s\(UInt32.random(in: 0...UInt32.max)).sock")
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(descriptor); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, listen(descriptor, 1) == 0 else { close(descriptor); return nil }
    }

    /// Gives back what arrives on one connection.
    func echo() {
        DispatchQueue.global().async { [descriptor] in
            let peer = accept(descriptor, nil, nil)
            var buffer = [UInt8](repeating: 0, count: 1024)
            while case let count = read(peer, &buffer, buffer.count), count > 0 { _ = write(peer, buffer, count) }
            close(peer)
        }
    }

    deinit { close(descriptor); unlink(path) }
}

@Suite(.timeLimit(.minutes(1))) struct UnixSocketTests {
    private static let canListen = SocketServer() != nil

    private func failure(_ path: String) async -> DBError? {
        do { _ = try await ByteStream.connect(toSocket: path, timeout: .seconds(5)) } catch { return error as? DBError }
        return nil
    }

    @Test(.enabled(if: canListen, "This sandbox does not allow Unix sockets")) func talksThroughASocket() async throws {
        let server = try #require(SocketServer())
        server.echo()
        let stream = try await ByteStream.connect(toSocket: server.path)
        try await stream.write(Data("ping".utf8))
        #expect(try await stream.read(exactly: 4) == Data("ping".utf8))
        #expect(!stream.isEncrypted)
    }

    @Test func explainsASocketThatIsNotThere() async {
        let path = "/tmp/maki-nothing/.s.PGSQL.5432"
        guard case .connection(let message) = await failure(path) else { return #expect(Bool(false)) }
        #expect(message.contains(path))
    }

    @Test(arguments: ["", "relative/.s.PGSQL.5432", "/tmp/a\u{0}b", "/" + String(repeating: "x", count: 104)]) func refusesPathsThatTheSystemWouldChange(path: String) async {
        guard case .connection(let message) = await failure(path) else { return #expect(Bool(false)) }
        #expect(message.hasSuffix("is not a valid path for a socket."))
    }
}
