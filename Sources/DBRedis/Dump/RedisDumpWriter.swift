import CryptoKit
import DBCore
import Foundation

/// Writes a dump: the header, then each key with `begin`, `append` and `end`, and then `finish`, which completes the file.
struct RedisDumpWriter {
    private let output: DumpWriter
    private var hasher = SHA256()
    /// Bytes of the value that wait for a group of three, which is what base64 encodes.
    private var rest = Data()
    /// Keys written so far.
    private(set) var keys = 0

    init(_ output: DumpWriter, header: RedisDumpHeader, date: Date = .now) throws {
        self.output = output
        try write(Data(header.line(createdAt: date).utf8))
    }

    /// Bytes of the file so far.
    var bytes: Int64 { output.bytes }

    /// - Parameter size: Bytes of the value that `append` is going to give.
    mutating func begin(key: Data, type: String, expiresAt: Int64?, size: Int) throws {
        var line = Data(#"{"key":""#.utf8)
        line.append(key.base64EncodedData())
        line.append(Data(#"","type":"\#(type.plain)","expiresAt":\#(expiresAt.map(String.init) ?? "null"),"size":\#(size),"value":""#.utf8))
        try write(line)
    }

    mutating func append(_ part: Data) throws {
        rest.append(part)
        let whole = rest.count / 3 * 3
        guard whole > 0 else { return }
        try write(rest.prefix(whole).base64EncodedData())
        rest = Data(rest.dropFirst(whole))
    }

    mutating func end() throws {
        try write(rest.base64EncodedData() + Data("\"}\n".utf8))
        rest = Data()
        keys += 1
    }

    mutating func finish(leftOut: Int) throws {
        try write(Data(RedisDumpEnd(keys: keys, leftOut: leftOut).start.utf8))
        try output.write(RedisDumpEnd.checksum(hasher.finalize()))
        try output.flush()
    }

    private mutating func write(_ data: Data) throws {
        hasher.update(data: data)
        try output.write(data)
    }
}
