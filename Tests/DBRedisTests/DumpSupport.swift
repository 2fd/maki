import CryptoKit
import DBCore
import DBRedis
import Foundation
import Synchronization
import System
import Testing

/// A file for one dump, without a name.
final class DumpFile: Sendable {
    let descriptor: FileDescriptor

    init(_ content: Data = Data()) throws {
        // In a sandbox, only the folder of the environment can be written.
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        var template = Array((folder + "/dbq-redis-XXXXXX").utf8CString)
        let number = mkstemp(&template)
        try #require(number >= 0)
        descriptor = FileDescriptor(rawValue: number)
        template.withUnsafeBufferPointer { _ = unlink($0.baseAddress!) }
        try descriptor.writeAll(content)
    }

    convenience init(_ text: String) throws { try self.init(bytes(text)) }

    deinit { try? descriptor.close() }

    var content: Data {
        get throws {
            let reader = try DumpReader(descriptor)
            return try reader.read(exactly: Int(reader.size))
        }
    }

    /// Without the final empty one.
    var lines: [String] { get throws { String(decoding: try content, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init) } }

    /// Completes the lines of a dump with a right final line, so that only the lines themselves can be wrong.
    static func sealed(_ lines: [String], keys: Int? = nil, leftOut: Int = 0) throws -> DumpFile {
        let start = lines.map { $0 + "\n" }.joined() + #"{"end":true,"keys":\#(keys ?? lines.count - 1),"leftOut":\#(leftOut),"#
        let digest = SHA256.hash(data: bytes(start)).map { String(format: "%02x", $0) }.joined()
        return try DumpFile(start + #""sha256":"\#(digest)"}"# + "\n")
    }

    static let header = #"{"format":"redisdump","version":1,"product":"Redis","serverVersion":"7.4.0","database":0,"clusterNode":false,"createdAt":"2026-01-02T03:04:05Z"}"#

    /// A dump with these strings, written by hand.
    static func strings(_ values: KeyValuePairs<String, String>, expiresAt: Int? = nil, setup: FakeRedis.Setup = .init()) throws -> DumpFile {
        try sealed([header] + values.map { key, value in
            let payload = Keyspace.serialized(Keyspace.Entry(value: .string(bytes(value))), setup)
            return line(key: bytes(key), type: "string", expiresAt: expiresAt, value: payload)
        })
    }

    static func line(key: Data, type: String, expiresAt: Int? = nil, value: Data) -> String {
        #"{"key":"\#(key.base64EncodedString())","type":"\#(type)","expiresAt":\#(expiresAt.map(String.init) ?? "null"),"size":\#(value.count),"value":"\#(value.base64EncodedString())"}"#
    }
}

/// What a progress handler was told.
final class ProgressLog: Sendable {
    private let state = Mutex<[DumpProgress]>([])
    var all: [DumpProgress] { state.withLock { $0 } }
    var handler: DumpProgressHandler { { progress in self.state.withLock { $0.append(progress) } } }
}

extension RedisSession {
    func dump(_ request: DumpRequest = DumpRequest(format: .redisKeys), to file: DumpFile, progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        try await dump(request, to: DumpWriter(file.descriptor), progress: progress)
    }

    /// Restores a file as the app does: it is inspected first.
    func restore(_ file: DumpFile, replacing: Bool = false, progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        let inspection = try await RedisDumpFile.inspect(DumpReader(file.descriptor))
        return try await restore(inspection, from: DumpReader(file.descriptor), options: RestoreOptions(replacesExisting: replacing), progress: progress)
    }
}

extension Keyspace {
    /// One key of each type, with names and values of any bytes.
    static func sample(now: Int = now) -> [Data: Entry] {
        let binary = Data((0...255).map { UInt8($0) })
        return [
            bytes("plain"): Entry(value: .string(bytes("hello"))),
            bytes("empty"): Entry(value: .string(Data())),
            Data(): Entry(value: .string(bytes("the key with no name"))),
            binary: Entry(value: .string(binary), expiresAt: now + 3_600_000),
            Data([0xFF, 0x0A, 0x22, 0x5C]): Entry(value: .list([binary, Data(), bytes("a\nb")])),
            bytes("ñandú 🦩"): Entry(value: .set([bytes("é"), binary]), expiresAt: now + 90_000_000_000),
            bytes("hash"): Entry(value: .hash([(bytes("f"), binary), (binary, bytes("v"))]), fieldExpirations: [bytes("f"): now + 1_000_000]),
            bytes("zset"): Entry(value: .zset([(bytes("one"), "1"), (binary, "-inf")]), expiresAt: now + 1_000_000),
            bytes("stream"): Entry(value: .stream([("1-0", [bytes("name"), bytes("Ana")]), ("2-0", [])])),
            bytes("json"): Entry(value: .module("ReJSON-RL", #"{"a":1}"#)),
        ]
    }
}

extension DBError {
    var isFile: Bool { if case .file = self { true } else { false } }
}
