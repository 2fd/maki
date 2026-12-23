import DBCore
import DBNet
import Foundation
import Testing
@testable import DBMySQL

/// Packets written by hand, byte by byte, from the layout in dev.mysql.com/doc/dev/mysql-server/latest. Each test names its page.
@Suite struct HandshakeWireTests {
    /// `page_protocol_connection_phase_packets_protocol_handshake_v10`, server without `CLIENT_PLUGIN_AUTH`.
    @Test func greetingWithoutPlugin() throws {
        let greeting = try Greeting(hex("""
            0a 35 2e 35 2e 36 32 2d 6c 6f 67 00 2a 01 00 00 51 77 37 3a 6d 58 32 2b 00 ff f7 21 02 00 00 00
            00 00 00 00 00 00 00 00 00 00 00 72 39 21 4c 7a 2e 4b 64 34 26 68 55 00
            """))
        #expect(greeting.serverVersion == "5.5.62-log")
        #expect(greeting.connectionID == 298)
        #expect(greeting.nonce == Data("Qw7:mX2+r9!Lz.Kd4&hU".utf8))
        #expect(greeting.capabilities.rawValue == 0xF7FF)
        #expect(greeting.authenticationPlugin == "mysql_native_password")
    }

    /// Same page, server with `CLIENT_PLUGIN_AUTH`.
    @Test func greetingWithPlugin() throws {
        let greeting = try Greeting(hex("""
            0a 35 2e 37 2e 34 34 00 39 30 00 00 61 31 42 32 63 33 44 34 00 ff ff 08 02 00 0f c0 15 00 00 00
            00 00 00 00 00 00 00 65 35 46 36 67 37 48 38 69 39 4a 30 00 6d 79 73 71 6c 5f 6e 61 74 69 76 65
            5f 70 61 73 73 77 6f 72 64 00
            """))
        #expect(greeting.serverVersion == "5.7.44")
        #expect(greeting.connectionID == 12_345)
        #expect(greeting.nonce == Data("a1B2c3D4e5F6g7H8i9J0".utf8))
        #expect(greeting.capabilities.rawValue == 0xC00F_FFFF)
        #expect(greeting.authenticationPlugin == "mysql_native_password")
    }

    /// Old servers leave out the zero after the plugin name (bug #59453 of MySQL).
    @Test func greetingWithoutFinalZero() throws {
        let greeting = try Greeting(hex("""
            0a 35 2e 35 2e 39 00 d2 04 00 00 7a 59 38 78 57 37 76 55 00 df f7 21 02 00 0f 80 15 00 00 00 00
            00 00 00 00 00 00 36 74 53 35 72 51 34 70 4f 33 6e 4d 00 6d 79 73 71 6c 5f 6e 61 74 69 76 65 5f
            70 61 73 73 77 6f 72 64
            """))
        #expect(greeting.serverVersion == "5.5.9")
        #expect(greeting.connectionID == 1234)
        #expect(greeting.nonce == Data("zY8xW7vU6tS5rQ4pO3nM".utf8))
        #expect(greeting.authenticationPlugin == "mysql_native_password")
    }

    private static let proof = "00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f 10 11 12 13"

    /// `page_protocol_connection_phase_packets_protocol_handshake_response`.
    @Test func responseWithDatabase() {
        let response = HandshakeResponse(
            capabilities: Capabilities(rawValue: 0x000F_A68D), maximumPacketSize: 0x0100_0000, characterSet: 33, username: "ada",
            authentication: hex(Self.proof), database: "shop", authenticationPlugin: "mysql_native_password")
        #expect(response.payload == hex("""
            8d a6 0f 00 00 00 00 01 21 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
            61 64 61 00 14 00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f 10 11 12 13 73 68 6f 70 00 6d 79
            73 71 6c 5f 6e 61 74 69 76 65 5f 70 61 73 73 77 6f 72 64 00
            """))
    }

    /// Same page, with connection attributes.
    @Test func responseWithAttributes() {
        let response = HandshakeResponse(
            capabilities: Capabilities(rawValue: 0x001E_A285), maximumPacketSize: 0x4000_0000, characterSet: 45, username: "grace",
            authentication: hex(Self.proof), database: nil, authenticationPlugin: "mysql_native_password",
            attributes: [("_os", "macos"), ("_pid", "4711"), ("program_name", "tests"), ("empty", "")])
        #expect(response.payload == hex("""
            85 a2 1e 00 00 00 00 40 2d 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
            67 72 61 63 65 00 14 00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f 10 11 12 13 6d 79 73 71 6c
            5f 6e 61 74 69 76 65 5f 70 61 73 73 77 6f 72 64 00 2e 03 5f 6f 73 05 6d 61 63 6f 73 04 5f 70 69
            64 04 34 37 31 31 0c 70 72 6f 67 72 61 6d 5f 6e 61 6d 65 05 74 65 73 74 73 05 65 6d 70 74 79 00
            """))
    }

    /// Same page: `Protocol::SSLRequest` is the response up to the user name.
    @Test func requestForTLS() {
        let request = HandshakeResponse.sslRequest(capabilities: Capabilities(rawValue: 0x000F_AE8D), maximumPacketSize: 0x0100_0000, characterSet: 8)
        #expect(request == hex("8d ae 0f 00 00 00 00 01 08") + Data(count: 23))
    }

    @Test func asksOnlyForWhatItUses() {
        let everything = Capabilities(rawValue: .max)
        let wanted = Capabilities.negotiated(offered: everything, hasDatabase: true, isInteractive: true, usesTLS: false)
        #expect(wanted.isDisjoint(with: [.multiStatements, .localFiles, .sessionTrack, .ssl]))
        #expect(wanted.isSuperset(of: [.foundRows, .multiResults, .deprecateEOF, .connectWithDatabase, .interactive, .protocol41]))
        #expect(Capabilities.negotiated(offered: .required, hasDatabase: true, isInteractive: true, usesTLS: true) == .required)
    }

    @Test func startTLSKeepsTheGreetingAndAnswersOnce() throws {
        let greeting = FakeWire.greeting(version: "8.4.5", connectionID: 7, nonce: Array(repeating: 65, count: 20), capabilities: FakeServer.allCapabilities,
                                         plugin: "caching_sha2_password")
        let packet = Data(FakeConnection.frame(greeting, sequence: 0))
        var prelude = MySQLStartTLS(hasDatabase: true, isInteractive: false)
        #expect(prelude.initialBytes.isEmpty)
        for length in [0, 3, 4, 20, packet.count - 1] {
            var partial = packet.prefix(length)
            #expect(prelude.consume(&partial) == .needMore)
            #expect(partial.count == length)
        }
        var received = packet + [0x16]
        guard case .upgrade(let request, let captured) = prelude.consume(&received) else { Issue.record("no upgrade"); return }
        #expect(captured == Data(greeting))
        #expect(received == Data([0x16]), "what follows is left for the caller to reject")
        #expect(request.count == 36)
        #expect([UInt8](request.prefix(4)) == [32, 0, 0, 1])
    }

    @Test func startTLSReportsRefusals() {
        func step(_ payload: [UInt8]) -> StartTLSStep {
            var prelude = MySQLStartTLS(hasDatabase: false, isInteractive: false)
            var received = Data(FakeConnection.frame(payload, sequence: 0))
            return prelude.consume(&received)
        }
        let withoutTLS = FakeWire.greeting(version: "5.7", connectionID: 7, nonce: Array(repeating: 65, count: 20),
                                           capabilities: FakeServer.allCapabilities & ~(1 << 11), plugin: "mysql_native_password")
        #expect(step(withoutTLS) == .refused)
        // A server that is full answers before the capabilities are known, so without SQLSTATE.
        #expect(step([0xFF, 0x10, 0x04] + Array("Too many connections".utf8)) == .failed("Too many connections"))
        var http = Data("HTTP/1.1 400 Bad Request\r\n".utf8)
        var prelude = MySQLStartTLS(hasDatabase: false, isInteractive: false)
        #expect(prelude.consume(&http) == .failed("The server does not speak the MySQL protocol."))
    }

    @Test func refusesOldServers() {
        // `page_protocol_connection_phase_packets_protocol_handshake_v9`: protocol 9 ends with an 8 byte scramble.
        let old = Data([9]) + Data("3.20.1\0".utf8) + Data([1, 0, 0, 0]) + Data("scramble\0".utf8)
        #expect(throws: DBError.unsupported("The server speaks an old MySQL protocol. Version 5.7 or later is needed.")) { try Greeting(old) }
    }
}

@Suite struct ResponseWireTests {
    /// `page_protocol_basic_ok_packet`.
    @Test func okPacket() throws {
        let packet = try CompletionPacket(ok: hex("00 05 00 03 00 01 00"))
        #expect(packet.affectedRows == 5)
        #expect(packet.status.rawValue == 3)
        #expect(packet.warningCount == 1)
        #expect(packet.info == nil)
    }

    /// `net_send_ok` in sql/protocol_classic.cc stores the message with its length, although the reference says it goes up to the end.
    @Test(arguments: [
        "00 03 00 22 00 01 00 28 526f7773206d6174636865643a203320204368616e6765643a203320205761726e696e67733a2031",
        "00 03 00 22 00 01 00 526f7773206d6174636865643a203320204368616e6765643a203320205761726e696e67733a2031",
    ])
    func okPacketWithInfo(dump: String) throws {
        let packet = try CompletionPacket(ok: hex(dump))
        #expect(packet.affectedRows == 3)
        #expect(packet.info == "Rows matched: 3  Changed: 3  Warnings: 1")
    }

    /// `page_protocol_basic_eof_packet`.
    @Test func eofPacket() throws {
        let packet = try CompletionPacket(eof: hex("fe 02 00 0a 00"))
        #expect(packet.status.rawValue == 10)
        #expect(packet.warningCount == 2)
    }

    /// `page_protocol_basic_err_packet`.
    @Test func errorPacket() throws {
        let error = try ErrorPacket(hex("""
            ff 7a 04 23 34 32 53 30 32 54 61 62 6c 65 20 27 73 68 6f 70 2e 78 27 20 64 6f 65 73 6e 27 74 20
            65 78 69 73 74
            """)).serverError
        #expect(error == ServerError(message: "Table 'shop.x' doesn't exist", code: "1146"))
    }

    /// `page_protocol_com_query_response_text_resultset_column_definition`: `SELECT total_cents AS total FROM shop.orders o`.
    @Test func columnWithAnAlias() throws {
        let column = try ColumnDefinition(hex("""
            03 64 65 66 04 73 68 6f 70 01 6f 06 6f 72 64 65 72 73 05 74 6f 74 61 6c 0b 74 6f 74 61 6c 5f 63
            65 6e 74 73 0c 2d 00 14 00 00 00 08 21 10 02 00 00
            """))
        #expect(column.name == "total")
        #expect(column.characterSet == 45)
        #expect(column.length == 20)
        #expect(column.type == 8)
        #expect(column.flags == 0x1021)
        #expect(column.decimals == 2)
    }

    /// The lengths count bytes and not letters.
    @Test func columnWithUnicodeName() throws {
        let column = try ColumnDefinition(hex("""
            03 64 65 66 06 74 69 65 6e 64 61 06 74 5f 61 c3 b1 6f 04 61 c3 b1 6f 09 6e 5f 67 72 c3 b6 c3 9f
            65 07 67 72 c3 b6 c3 9f 65 0c 21 00 f4 01 00 00 fd 80 80 01 00 00
            """))
        #expect(column.name == "n_größe")
        #expect(column.type == 253)
        #expect(column.flags == 0x8080)
    }

    /// `page_protocol_basic_dt_integers` and `page_protocol_com_query_response_text_resultset_row`.
    @Test func lengthEncodedValues() throws {
        func integer(_ dump: String) throws -> UInt64 {
            var reader = WireReader(hex(dump))
            return try reader.lengthEncodedInteger()
        }
        #expect(try integer("fa") == 250)
        #expect(try integer("fc fb 00") == 251)
        #expect(try integer("fd 00 00 01") == 65536)
        #expect(try integer("fe 00 00 00 01 00 00 00 00") == 1 << 24)
        #expect(throws: DBError.self) { try integer("ff") }
        #expect(throws: DBError.self) { try integer("fc fb") }
        var row = WireReader(hex("01 31 fb 03 61 62 63 00"))
        #expect(try row.rowField() == Data("1".utf8))
        #expect(try row.rowField() == nil)
        #expect(try row.rowField() == Data("abc".utf8))
        #expect(try row.rowField() == Data())
        #expect(row.isAtEnd)
    }

    @Test func lengthsPastTheEndAreRejected() {
        var huge = WireReader(hex("fe ff ff ff ff ff ff ff ff 41"))
        #expect(throws: DBError.self) { try huge.lengthEncodedBytes() }
        var short = WireReader(hex("05 41 42"))
        #expect(throws: DBError.self) { try short.lengthEncodedBytes() }
    }

    /// A row whose first value takes 16 MB or more also starts with `0xFE` (`page_protocol_basic_eof_packet`).
    @Test func rowsThatLookLikeTheEnd() throws {
        #expect(try CompletionPacket(endOfRows: hex("fe 00 00 02 00"), capabilities: []) != nil)
        #expect(try CompletionPacket(endOfRows: hex("fe 00 00 02 00"), capabilities: .deprecateEOF) != nil)
        #expect(try CompletionPacket(endOfRows: hex("fe 00 00 02 00 00 00"), capabilities: .deprecateEOF) != nil)
        #expect(try CompletionPacket(endOfRows: hex("fe 00 00 02 00 00 00 41 41 41"), capabilities: []) == nil)
        #expect(try CompletionPacket(endOfRows: Data([0xFE]) + Data(count: 0xFF_FFFF), capabilities: .deprecateEOF) == nil)
    }
}

@Suite struct AuthenticationVectorTests {
    // The hashes were calculated with `openssl dgst`, from the formulas in the reference.
    private static let nonce = Data("Database-app-nonce-1".utf8), binaryNonce = hex("010203040506070809101112131415161718191a")

    private func scramble(_ method: AuthenticationMethod, _ nonce: Data, _ password: String) throws -> Data {
        try method.response(password: password, nonce: nonce, isEncrypted: false)
    }

    /// `page_protocol_connection_phase_authentication_methods_native_password_authentication`:
    /// SHA1(password) XOR SHA1(nonce + SHA1(SHA1(password)))
    @Test func nativePassword() throws {
        #expect(try scramble(.nativePassword, Self.nonce, "correct horse") == hex("8eb8d5e7d6a3770a6697aa03fdf971bfaad49f63"))
        #expect(try scramble(.nativePassword, Self.binaryNonce, "contraseña") == hex("ad64ba792c636459b7190522f0ec130cda1cfef0"))
    }

    /// `page_caching_sha2_authentication_exchanges`: SHA256(password) XOR SHA256(SHA256(SHA256(password)) + nonce)
    @Test func cachingSHA2() throws {
        #expect(try scramble(.cachingSHA2, Self.nonce, "correct horse") == hex("5c2e0264e818335630ddf7b5c1ed28f1a29f5d69aac75923615cf71e92c2a6b0"))
        #expect(try scramble(.cachingSHA2, Self.nonce, "another one") == hex("10e53ecb877a2df8fac77a9511a23c9273b79dcc5cc1e8a433e73a43c5d16083"))
        #expect(try scramble(.cachingSHA2, Self.binaryNonce, "contraseña") == hex("e23a3a453502f2675fea454a0694473e002b64eeeb5087ac25168f5f5c01aa67"))
    }

    @Test(arguments: [AuthenticationMethod.nativePassword, .cachingSHA2]) func emptyPasswordSendsNothing(method: AuthenticationMethod) throws {
        #expect(try scramble(method, Data(repeating: 7, count: 20), "").isEmpty)
    }

    @Test(arguments: [0, 8, 19, 21]) func nonceMustHave20Bytes(count: Int) {
        #expect(throws: DBError.self) { try scramble(.nativePassword, Data(repeating: 7, count: count), "secret") }
        #expect(throws: DBError.self) { try scramble(.cachingSHA2, Data(repeating: 7, count: count), "secret") }
        #expect(throws: DBError.self) {
            try AuthenticationMethod.encrypted(password: "secret", nonce: Data(count: count), publicKeyPEM: Data(TestKeys.shared.get().publicKeyPEM.utf8))
        }
    }

    @Test(arguments: ["", "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----", "no key"]) func invalidPublicKeys(pem: String) {
        #expect(throws: DBError.protocolViolation("The server sent an invalid public key.")) {
            try AuthenticationMethod.encrypted(password: "secret", nonce: Data(repeating: 7, count: 20), publicKeyPEM: Data(pem.utf8))
        }
    }

    @Test func credentialsNeverPrintThePassword() throws {
        let credentials = try Credentials(username: "root", password: "hunter2")
        var dumped = ""
        dump(credentials, to: &dumped)
        for text in ["\(credentials)", String(reflecting: credentials), dumped] { #expect(!text.contains("hunter2")) }
        #expect(throws: DBError.self) { try Credentials(username: "ro\0ot", password: nil) }
        #expect(throws: DBError.self) { try Credentials(username: "root", password: "a\0b") }
    }
}
