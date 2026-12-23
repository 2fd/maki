import DBCore
import Foundation

/// The messages that a server sends by itself when a client connects. The rest of the module is a client, and only reads them.
///
/// Layouts: https://www.postgresql.org/docs/current/protocol-message-formats.html
enum ToolGreeting {
    private static let version = Int32(3 << 16)

    /// Everything from AuthenticationOk to the first ReadyForQuery.
    static func welcome(protocolVersion: Int32, options: [String], parameters: [String: String], key: BackendKey) throws(DBError) -> Data {
        var data = Data()
        if protocolVersion != version || !options.isEmpty {
            // NegotiateProtocolVersion: 3.0, and none of the options that start with `_pq_.`.
            data += message("v", bytes(version) + bytes(Int32(options.count)) + options.map(string).joined())
        }
        data += message("R", bytes(Int32(0)))
        for (name, value) in parameters.sorted(by: { $0.key < $1.key }) { data += message("S", string(name) + string(value)) }
        return data + message("K", key.encoded) + message("Z", Data([TransactionStatus.idle.rawValue]))
    }

    /// After this, a client gives up.
    static func refusal(_ text: String, code: String) -> Data {
        let fields = [("S", "FATAL"), ("V", "FATAL"), ("C", code), ("M", text)]
        return message("E", fields.map { Data($0.0.utf8) + string($0.1) }.joined() + Data([0]))
    }

    /// - Parameter body: Of the startup message, without its length and version.
    static func unknownOptions(in body: Data) throws(DBError) -> [String] {
        var reader = ByteReader(ArraySlice(body)), options: [String] = []
        while case let name = try reader.string(), !name.isEmpty {
            _ = try reader.string()
            if name.hasPrefix("_pq_.") { options.append(name) }
        }
        return options
    }

    private static func message(_ type: Unicode.Scalar, _ body: some Sequence<UInt8>) -> Data {
        let body = Data(body)
        return Data([UInt8(ascii: type)]) + bytes(Int32(body.count + 4)) + body
    }

    private static func string(_ text: String) -> Data { Data(text.utf8.filter { $0 != 0 }) + [0] }
    private static func bytes(_ number: Int32) -> Data { withUnsafeBytes(of: number.bigEndian) { Data($0) } }
}

extension BackendKey {
    /// As it goes in BackendKeyData and in a cancel request.
    var encoded: Data { withUnsafeBytes(of: processID.bigEndian) { Data($0) } + secret }
}
