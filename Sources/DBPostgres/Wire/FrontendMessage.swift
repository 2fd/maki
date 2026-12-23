import DBCore
import Foundation

/// Messages to the server, already encoded. There is no value to print by accident, because some carry credentials (CON-9).
///
/// Layouts: https://www.postgresql.org/docs/current/protocol-message-formats.html
enum FrontendMessage {
    /// 1234 and 5679 in place of a protocol version.
    static let sslRequest = Data([0, 0, 0, 8, 0x04, 0xD2, 0x16, 0x2F])
    static let sync = Data([UInt8(ascii: "S"), 0, 0, 0, 4])
    static let terminate = Data([UInt8(ascii: "X"), 0, 0, 0, 4])

    /// Asks for protocol 3.0, which every server and pooler speaks.
    static func startup(_ parameters: [(name: String, value: String)]) throws(DBError) -> Data {
        var body = Body()
        body.append(Int32(3 << 16))
        for parameter in parameters {
            try body.append(parameter.name)
            try body.append(parameter.value)
        }
        body.append(UInt8(0))
        return try body.framed(type: nil)
    }

    /// Goes alone on its own connection. 1234 and 5678 in place of a protocol version.
    static func cancelRequest(_ key: BackendKey) throws(DBError) -> Data {
        var body = Body()
        body.append(Int32(1234 << 16 | 5678))
        body.append(key.processID)
        body.append(key.secret)
        return try body.framed(type: nil)
    }

    static func password(_ text: String) throws(DBError) -> Data {
        try framed("p") { body throws(DBError) in try body.append(text) }
    }

    static func saslInitialResponse(mechanism: String, _ response: Data) throws(DBError) -> Data {
        try framed("p") { body throws(DBError) in
            try body.append(mechanism)
            body.append(try length(response.count))
            body.append(response)
        }
    }

    static func saslResponse(_ response: Data) throws(DBError) -> Data {
        try framed("p") { body in body.append(response) }
    }

    static func query(_ text: String) throws(DBError) -> Data {
        try framed("Q") { body throws(DBError) in try body.append(text) }
    }

    /// Text in the encoding of the connection, whatever it is.
    static func query(_ text: Data) throws(DBError) -> Data {
        guard !text.contains(0) else { throw .unsupported("Text for PostgreSQL cannot contain a zero byte.") }
        return try framed("Q") { body in
            body.append(text)
            body.append(UInt8(0))
        }
    }

    static let copyDone = Data([UInt8(ascii: "c"), 0, 0, 0, 4])

    static func copyData(_ rows: Data) throws(DBError) -> Data {
        try framed("d") { body in body.append(rows) }
    }

    /// One statement through the extended protocol, unnamed and without parameters, with every value as text.
    ///
    /// The portal is closed before the Sync, because CockroachDB refuses to run anything else while one is suspended.
    /// - Parameter maximumRows: 0 means all.
    static func extendedQuery(_ text: String, maximumRows: Int32) throws(DBError) -> Data {
        let unnamed = ""
        var data = try framed("P") { body throws(DBError) in
            try body.append(unnamed)
            try body.append(text)
            body.append(Int16(0))
        }
        data += try framed("B") { body throws(DBError) in
            try body.append(unnamed)
            try body.append(unnamed)
            body.append(Int16(0))
            body.append(Int16(0))
            body.append(Int16(0))
        }
        data += try framed("D") { body throws(DBError) in
            body.append(UInt8(ascii: "P"))
            try body.append(unnamed)
        }
        data += try framed("E") { body throws(DBError) in
            try body.append(unnamed)
            body.append(maximumRows)
        }
        data += try framed("C") { body throws(DBError) in
            body.append(UInt8(ascii: "P"))
            try body.append(unnamed)
        }
        return data + sync
    }

    static func copyFail(_ reason: String) throws(DBError) -> Data {
        try framed("f") { body throws(DBError) in try body.append(reason) }
    }

    // MARK: Encoding

    private static func framed(_ type: Unicode.Scalar, _ fill: (inout Body) throws(DBError) -> Void) throws(DBError) -> Data {
        var body = Body()
        try fill(&body)
        return try body.framed(type: UInt8(ascii: type))
    }

    private static func length(_ count: Int) throws(DBError) -> Int32 {
        guard let length = Int32(exactly: count) else { throw .unsupported("The text is too long for PostgreSQL.") }
        return length
    }

    private struct Body {
        private var data = Data()

        mutating func append(_ byte: UInt8) { data.append(byte) }
        mutating func append(_ bytes: Data) { data.append(bytes) }
        mutating func append(_ number: some FixedWidthInteger) { withUnsafeBytes(of: number.bigEndian) { data.append(contentsOf: $0) } }

        /// Strings end at the first zero byte, so one inside would hide the rest of the text from the server.
        mutating func append(_ text: String) throws(DBError) {
            guard !text.utf8.contains(0) else { throw .unsupported("Text for PostgreSQL cannot contain a zero byte.") }
            data.append(contentsOf: text.utf8)
            data.append(0)
        }

        func framed(type: UInt8?) throws(DBError) -> Data {
            var frame = Data(capacity: data.count + 5)
            if let type { frame.append(type) }
            let length = try FrontendMessage.length(data.count + 4)
            withUnsafeBytes(of: length.bigEndian) { frame.append(contentsOf: $0) }
            frame.append(data)
            return frame
        }
    }
}
