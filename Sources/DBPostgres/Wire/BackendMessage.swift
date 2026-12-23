import DBCore
import Foundation

/// Identifies the server process of a connection, to cancel what it runs.
struct BackendKey: Sendable, Hashable {
    var processID: Int32
    /// 4 bytes in protocol 3.0. Whoever knows it can cancel the queries of this connection.
    var secret: Data
}

enum TransactionStatus: UInt8, Sendable {
    case idle = 0x49 // I
    case open = 0x54 // T
    case failed = 0x45 // E
}

struct FieldDescription: Sendable, Hashable {
    var name: String
    var typeOID: UInt32
    var typeModifier: Int32
    /// Only a `FETCH` from a binary cursor does this in the simple protocol.
    var isBinary: Bool
}

/// Content of an ErrorResponse or a NoticeResponse.
struct ServerReport: Sendable, Hashable {
    private var fields: [UInt8: String] = [:]

    init(reading reader: inout ByteReader) throws(DBError) {
        while case let type = try reader.byte(), type != 0 { fields[type] = try reader.string() }
    }

    private subscript(_ type: Unicode.Scalar) -> String? { fields[UInt8(ascii: type)] }

    /// SQLSTATE
    var code: String? { self["C"] }
    var isFatal: Bool { ["FATAL", "PANIC"].contains(self["V"] ?? self["S"]) }

    /// - Parameter position: Turns a one-based position in characters into the one to report.
    func error(position: (Int) -> Int?) -> ServerError {
        let detail = [self["D"], self["W"]].compactMap { $0 }.joined(separator: "\n")
        return ServerError(message: self["M"] ?? "The server reported an error without a message.", code: code,
                           detail: detail.isEmpty ? nil : detail, hint: self["H"], position: self["P"].flatMap { Int($0) }.flatMap(position))
    }

    var noticeText: String {
        let message = "\(self["S"] ?? "NOTICE"): \(self["M"] ?? "")"
        return [message, self["D"], self["H"]].compactMap { $0 }.joined(separator: "\n")
    }
}

/// Messages from the server.
enum BackendMessage {
    enum Authentication {
        case ok, cleartextPassword
        case md5Password(salt: Data)
        case sasl(mechanisms: [String])
        case saslContinue(Data)
        case saslFinal(Data)
        case unsupported(String)
    }

    case authentication(Authentication)
    case backendKey(BackendKey)
    case parameterStatus(name: String, value: String)
    case readyForQuery(TransactionStatus)
    case rowDescription([FieldDescription])
    /// Read with `DataRow`, once it is known what to do with it.
    case dataRow(ArraySlice<UInt8>)
    case commandComplete(tag: String)
    case emptyQuery
    case portalSuspended
    case error(ServerReport)
    case notice(ServerReport)
    case notification(channel: String, payload: String)
    case copyIn
    case copyOut
    case copyData
    /// Steps of the protocol that carry no information for this client.
    case progress

    init(type: UInt8, body: ArraySlice<UInt8>) throws(DBError) {
        var reader = ByteReader(body)
        switch Unicode.Scalar(type) {
        case "R":
            self = .authentication(try Self.authentication(&reader))
        case "K":
            let processID = try reader.int32()
            let secret = Data(reader.rest())
            guard (4...256).contains(secret.count) else { throw ByteReader.malformed }
            self = .backendKey(BackendKey(processID: processID, secret: secret))
        case "S":
            self = .parameterStatus(name: try reader.string(), value: try reader.string())
        case "Z":
            guard let status = TransactionStatus(rawValue: try reader.byte()) else { throw ByteReader.malformed }
            self = .readyForQuery(status)
        case "T":
            self = .rowDescription(try Self.fields(&reader))
        case "D":
            self = .dataRow(reader.rest())
        case "C":
            self = .commandComplete(tag: try reader.string())
        case "I":
            self = .emptyQuery
        case "s":
            self = .portalSuspended
        case "E":
            self = .error(try ServerReport(reading: &reader))
        case "N":
            self = .notice(try ServerReport(reading: &reader))
        case "A":
            _ = try reader.int32()
            self = .notification(channel: try reader.string(), payload: try reader.string())
        case "G":
            _ = reader.rest()
            self = .copyIn
        case "H":
            _ = reader.rest()
            self = .copyOut
        case "d":
            _ = reader.rest()
            self = .copyData
        // Parse, Bind and Close complete, NoData, CopyDone, ParameterDescription and NegotiateProtocolVersion.
        // The last one may come even though 3.0 is the oldest version, because it also lists unknown options.
        case "1", "2", "3", "n", "c", "t", "v":
            _ = reader.rest()
            self = .progress
        default:
            throw .protocolViolation("The server sent an unknown type of message.")
        }
        try reader.finish()
    }

    private static func authentication(_ reader: inout ByteReader) throws(DBError) -> Authentication {
        switch try reader.int32() {
        case 0: return .ok
        case 3: return .cleartextPassword
        case 5: return .md5Password(salt: Data(try reader.bytes(4)))
        case 10:
            var mechanisms: [String] = []
            while case let name = try reader.string(), !name.isEmpty { mechanisms.append(name) }
            return .sasl(mechanisms: mechanisms)
        case 11: return .saslContinue(Data(reader.rest()))
        case 12: return .saslFinal(Data(reader.rest()))
        case 2: return .unsupported("Kerberos V5")
        case 7: return .unsupported("GSSAPI")
        case 9: return .unsupported("SSPI")
        case let code:
            _ = reader.rest()
            return .unsupported("an unknown method (\(code))")
        }
    }

    private static func fields(_ reader: inout ByteReader) throws(DBError) -> [FieldDescription] {
        var fields: [FieldDescription] = []
        for _ in 0..<(try reader.count()) {
            let name = try reader.string()
            // Table, column number.
            _ = try reader.bytes(6)
            let type = try reader.oid()
            // Size in bytes.
            _ = try reader.int16()
            let modifier = try reader.int32()
            let format = try reader.int16()
            guard format == 0 || format == 1 else { throw ByteReader.malformed }
            fields.append(FieldDescription(name: name, typeOID: type, typeModifier: modifier, isBinary: format == 1))
        }
        return fields
    }
}

/// The values of one row, in the order of the row description.
enum DataRow {
    static func read<Value>(_ body: ArraySlice<UInt8>, columnCount: Int,
                            _ value: (_ column: Int, ArraySlice<UInt8>?) -> Value) throws(DBError) -> [Value] {
        var reader = ByteReader(body)
        guard try reader.count() == columnCount else { throw ByteReader.malformed }
        var values: [Value] = []
        values.reserveCapacity(columnCount)
        for column in 0..<columnCount {
            let length = try reader.int32()
            guard length >= -1 else { throw ByteReader.malformed }
            values.append(value(column, length == -1 ? nil : try reader.bytes(Int(length))))
        }
        try reader.finish()
        return values
    }
}
