import DBCore
import DBNet
import Foundation

/// `Protocol::HandshakeV10`, the first packet of the server.
struct Greeting {
    var serverVersion: String
    var connectionID: UInt32
    /// Random bytes that the password hash is mixed with, without the trailing zero.
    var nonce: Data
    var capabilities: Capabilities
    var authenticationPlugin: String

    init(_ payload: Data) throws {
        var reader = WireReader(payload)
        guard try reader.uint8() == 10 else { throw DBError.unsupported("The server speaks an old MySQL protocol. Version 5.7 or later is needed.") }
        serverVersion = String(decoding: reader.nulTerminatedBytes(), as: UTF8.self)
        connectionID = try reader.uint32()
        nonce = try reader.bytes(8)
        try reader.skip(1)
        let lowerCapabilities = UInt32(try reader.uint16())
        try reader.skip(3) // character set and status
        capabilities = Capabilities(rawValue: lowerCapabilities | UInt32(try reader.uint16()) << 16)
        guard capabilities.isSuperset(of: .required) else {
            throw DBError.unsupported("The server speaks an old MySQL protocol. Version 5.7 or later is needed.")
        }
        let nonceLength = Int(try reader.uint8())
        try reader.skip(10)
        nonce.append(try reader.bytes(max(13, nonceLength - 8)))
        nonce = nonce.withoutTrailingZero
        authenticationPlugin = capabilities.contains(.pluginAuth) ? String(decoding: reader.nulTerminatedBytes(), as: UTF8.self)
            : AuthenticationMethod.nativePassword.rawValue
    }

    /// The error that a server sends instead of a greeting when it takes no more connections or blocks this host.
    static func refusal(_ payload: Data) -> String? {
        payload.first == ErrorPacket.header ? (try? ErrorPacket(payload))?.serverError.message : nil
    }
}

extension Data {
    var withoutTrailingZero: Data { last == 0 ? Data(dropLast()) : self }
}

/// `Protocol::HandshakeResponse41`, and `Protocol::SSLRequest`, which is its beginning.
struct HandshakeResponse {
    /// `utf8mb4_general_ci`, which every supported version knows. The session sets the character set again once connected.
    static let utf8mb4: UInt8 = 45
    static let maximumPacketSize: UInt32 = 1 << 30

    var capabilities: Capabilities
    var maximumPacketSize = Self.maximumPacketSize
    var characterSet = Self.utf8mb4
    var username: String
    var authentication: Data
    var database: String?
    var authenticationPlugin: String
    var attributes: [(name: String, value: String)] = []

    static func sslRequest(capabilities: Capabilities, maximumPacketSize: UInt32 = Self.maximumPacketSize, characterSet: UInt8 = Self.utf8mb4) -> Data {
        var payload = Data()
        payload.append(littleEndian: capabilities.rawValue)
        payload.append(littleEndian: maximumPacketSize)
        payload.append(characterSet)
        payload.append(Data(count: 23))
        return payload
    }

    var payload: Data {
        var payload = Self.sslRequest(capabilities: capabilities, maximumPacketSize: maximumPacketSize, characterSet: characterSet)
        payload.append(nulTerminated: username)
        // Never longer than 250 bytes, so both forms of the length are the same byte.
        payload.append(lengthEncoded: authentication)
        if capabilities.contains(.connectWithDatabase) { payload.append(nulTerminated: database ?? "") }
        if capabilities.contains(.pluginAuth) { payload.append(nulTerminated: authenticationPlugin) }
        if capabilities.contains(.connectAttributes) {
            var pairs = Data()
            for attribute in attributes {
                pairs.append(lengthEncoded: Data(attribute.name.utf8))
                pairs.append(lengthEncoded: Data(attribute.value.utf8))
            }
            payload.append(lengthEncoded: pairs)
        }
        return payload
    }
}

/// The server greets, the client asks for TLS, and both start the TLS handshake. The greeting is kept: the server does not repeat it.
struct MySQLStartTLS: StartTLSPrelude {
    let hasDatabase: Bool
    let isInteractive: Bool
    let initialBytes = Data()

    mutating func consume(_ received: inout Data) -> StartTLSStep {
        guard received.count >= 4 else { return .needMore }
        let bytes = [UInt8](received.prefix(4))
        let length = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16
        guard length <= 4096, bytes[3] == 0 else { return .failed("The server does not speak the MySQL protocol.") }
        guard received.count >= 4 + length else { return .needMore }
        let payload = Data(received.dropFirst(4).prefix(length))
        received.removeFirst(4 + length)
        if let refusal = Greeting.refusal(payload) { return .failed(refusal) }
        do {
            let offered = try Greeting(payload).capabilities
            guard offered.contains(.ssl) else { return .refused }
            let capabilities = Capabilities.negotiated(offered: offered, hasDatabase: hasDatabase, isInteractive: isInteractive, usesTLS: true)
            let request = HandshakeResponse.sslRequest(capabilities: capabilities)
            var packet = Data()
            packet.append(littleEndian: UInt32(request.count), bytes: 3)
            packet.append(1)
            packet.append(request)
            return .upgrade(sending: packet, captured: payload)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
