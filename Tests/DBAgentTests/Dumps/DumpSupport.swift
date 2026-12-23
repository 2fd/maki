import DBCore
import Darwin
import Foundation
import System
import Testing
@testable import DBAgent

/// A pipe whose reading end tells when nobody has the other one any more. With it a test knows that no descriptor was left open.
final class Witness: Sendable {
    let reading: Int32
    /// The test closes it once it has sent it.
    let writing: Int32

    init() {
        var ends: [Int32] = [0, 0]
        precondition(pipe(&ends) == 0, "pipe failed")
        (reading, writing) = (ends[0], ends[1])
    }

    deinit { close(reading) }

    var isAlone: Bool {
        var state = pollfd(fd: reading, events: Int16(POLLIN), revents: 0)
        return poll(&state, 1, 0) == 1 && state.revents & Int16(POLLHUP) != 0
    }
}

/// Sends bytes with any number of descriptors, as a hostile program could. Returns what `sendmsg` says.
@discardableResult
func sendRaw(_ bytes: [UInt8], with descriptors: [Int32], on socket: Int32) -> Int {
    let header = MemoryLayout<cmsghdr>.size
    var control = Data(count: header + descriptors.count * 4), bytes = bytes
    control.withUnsafeMutableBytes { control in
        control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(control.count), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
        for (index, descriptor) in descriptors.enumerated() { control.storeBytes(of: descriptor, toByteOffset: header + index * 4, as: Int32.self) }
    }
    return bytes.withUnsafeMutableBytes { bytes in
        var vector = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
        return withUnsafeMutablePointer(to: &vector) { vector in
            control.withUnsafeMutableBytes { control in
                var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                return sendmsg(socket, &message, 0)
            }
        }
    }
}

func framed(_ json: String) -> [UInt8] { withUnsafeBytes(of: UInt32(json.utf8.count).bigEndian, Array.init) + Array(json.utf8) }

/// The path as the kernel says it: `/tmp` is a link, for example.
func kernelPath(_ path: String) -> String {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    return realpath(path, &buffer) == nil ? path : String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}

/// A file with a name, open in one way.
final class OpenFile: Sendable {
    let path: String
    let file: FileDescriptor

    init(_ path: String, _ contents: String? = nil, _ mode: Int32) throws {
        if let contents { try Data(contents.utf8).write(to: URL(filePath: path)) }
        let descriptor = open(path, mode, 0o600)
        try #require(descriptor >= 0, "\(path): \(String(cString: strerror(errno)))")
        self.path = path
        file = FileDescriptor(rawValue: descriptor)
    }

    deinit { close(file.rawValue) }

    var contents: String? { (try? Data(contentsOf: URL(filePath: path))).map { String(decoding: $0, as: UTF8.self) } }
}

extension Harness {
    static let writable = connection(access: .readWrite)

    func dump(_ operation: AgentJob.Operation = .dump(), on connection: String = "shop", to file: FileDescriptor?, database: String? = nil, timeout: Duration? = nil,
              onProgress: @escaping AgentClient.ProgressHandler = { _ in }) async throws -> AgentTransfer {
        let job = AgentJob(connection: connection, operation: operation, database: database, reason: "To test", timeout: timeout)
        guard case .transfer(let transfer) = try await client.perform(.run(job), with: file, onProgress: onProgress) else {
            throw NeverHappened(description: "The reply is not a transfer")
        }
        return transfer
    }

    func restore(_ options: RestoreOptions = RestoreOptions(), on connection: String = "shop", from file: FileDescriptor?, database: String? = nil, timeout: Duration? = nil,
                 onProgress: @escaping AgentClient.ProgressHandler = { _ in }) async throws -> AgentTransfer {
        try await dump(.restore(options), on: connection, to: file, database: database, timeout: timeout, onProgress: onProgress)
    }

    /// The outcome of the only request, once it has one.
    func outcome() async throws -> AuditRecord {
        try await eventually("it is logged") { audit.records.contains { $0.outcome != .running } }
        return try #require(audit.records.only)
    }
}
