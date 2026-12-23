import DBCore
import DBLanguage
import DBNet
import Foundation
import Testing
@testable import DBMongo

/// Bytes put together by hand from https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/#op_msg
struct WireMessageTests {
    /// `{ping: 1, $db: "admin"}` is 30 bytes: 4 + (1+5+4) + (1+4+4+6) + 1.
    private static let ping = "1E000000" + "1070696E670001000000" + "022464620006000000" + "61646D696E00" + "00"
    private static let ok = "11000000" + "016F6B00" + "000000000000F03F" + "00"

    private func payload(_ hex: String) throws -> Data { Data(try #require([UInt8](hex: hex))) }

    @Test func request() throws {
        // messageLength 51, requestID 7, responseTo 0, opCode 2013; flagBits 0; kind 0.
        let expected = "33000000" + "07000000" + "00000000" + "DD070000" + "00000000" + "00" + Self.ping
        #expect(try WireMessage.request(["ping": 1, "$db": "admin"], id: 7) == [UInt8](hex: expected))
    }

    @Test func reply() throws {
        // messageLength 38, requestID 42, responseTo 7, opCode 2013.
        let header = try payload("26000000" + "2A000000" + "07000000" + "DD070000")
        #expect(try WireMessage.payloadSize(header: header, replyTo: 7) == 22)
        #expect(try WireMessage.reply(payload: payload("00000000" + "00" + Self.ok)) == ["ok": .double(1)])
    }

    /// Bit 0 announces 4 more bytes. Optional bits (16 to 31) are ignored.
    @Test func checksumAndOptionalFlags() throws {
        #expect(try WireMessage.reply(payload: payload("01000000" + "00" + Self.ok + "DEADBEEF")) == ["ok": .double(1)])
        #expect(try WireMessage.reply(payload: payload("00000080" + "00" + Self.ok)) == ["ok": .double(1)])
    }

    /// The sequences of https://github.com/mongodb/specifications/blob/master/source/message/OP_MSG.md, as the reader may merge them.
    @Test func documentSequence() throws {
        // {a: 1} is 12 bytes; the section has its size, "documents" and two of them.
        let one = "0C000000" + "10610001000000" + "00"
        let section = "01" + "26000000" + "646F63756D656E747300" + one + one
        let message = try WireMessage.reply(payload: payload("00000000" + "00" + Self.ok + section))
        #expect(message == ["ok": .double(1), "documents": [["a": 1], ["a": 1]]])
    }

    /// The same in a request: the size of the section counts itself and not the kind before it.
    @Test func requestWithDocuments() throws {
        let one = "0C000000" + "10610001000000" + "00"
        let section = "01" + "26000000" + "646F63756D656E747300" + one + one
        let expected = "5A000000" + "07000000" + "00000000" + "DD070000" + "00000000" + "00" + Self.ping + section
        var documents = RawDocuments()
        for _ in 0..<2 { documents.append(try #require([UInt8](hex: one))[...]) }
        #expect(try WireMessage.request(["ping": 1, "$db": "admin"], id: 7, documents: ("documents", documents)) == [UInt8](hex: expected))
        #expect(documents.count == 2 && documents.selecting([1]).bytes == [UInt8](hex: one) && documents.selecting([]).count == 0)
    }

    /// `{cursor: {nextBatch: [{a: 1}, {a: 1}], id: 0}, ok: 1.0}`: the documents come apart, without the names that the array gives them.
    @Test func repliesWithTheirBatchApart() throws {
        let one = "0C000000" + "10610001000000" + "00"
        let list = "23000000" + "033000" + one + "033100" + one + "00"
        let cursor = "3F000000" + "046E657874426174636800" + list + "12696400" + "0000000000000000" + "00"
        let body = "58000000" + "03637572736F7200" + cursor + "016F6B00" + "000000000000F03F" + "00"
        let reply = try WireMessage.reply(payload: payload("00000000" + "00" + body), separatesBatch: true)
        #expect(reply.document == ["cursor": ["id": .int64(0)], "ok": .double(1)])
        #expect(reply.batch.count == 2 && reply.batch.bytes == [UInt8](hex: one + one))
        #expect(try WireMessage.reply(payload: payload("00000000" + "00" + Self.ok), separatesBatch: true).batch.count == 0)
    }

    private static let brokenReplies: [(String, String)] = [
        ("no flags", "000000"), ("no sections", "00000000"), ("no body", "0000000001060000006100"),
        ("unknown required flag", "0400000000\(ok)"), ("more to come", "0200000000\(ok)"),
        ("unknown section", "0000000002\(ok)"), ("two bodies", "0000000000\(ok)00\(ok)"),
        ("section longer than the message", "000000000012000000016F6B00000000000000F03F00"),
        ("negative section", "0000000000FFFFFFFF00"), ("trailing bytes", "0000000000\(ok)00"),
        ("sequence without end of name", "0000000000\(ok)01060000006161"),
        ("only a checksum", "010000000000"),
    ]
    @Test(arguments: brokenReplies)
    func malformedReplies(_ name: String, _ hex: String) throws {
        let bytes = try payload(hex)
        #expect(throws: DBError.self, "\(name)") { try WireMessage.reply(payload: bytes) }
    }

    private static let brokenHeaders: [(String, String)] = [
        ("wrong opcode (OP_REPLY)", "260000002A0000000700000001000000"), ("answer to another request", "260000002A00000008000000DD070000"),
        ("negative length", "FFFFFFFF2A00000007000000DD070000"), ("over 48 MB", "016CDC022A00000007000000DD070000"),
        ("shorter than a header", "0F0000002A00000007000000DD070000"), ("short header", "26000000"),
    ]
    @Test(arguments: brokenHeaders)
    func malformedHeaders(_ name: String, _ hex: String) throws {
        let bytes = try payload(hex)
        #expect(throws: DBError.self, "\(name)") { try WireMessage.payloadSize(header: bytes, replyTo: 7) }
    }

    /// Servers cut messages at a byte: `errmsg` is "é" without its second byte. Other documents must not be repaired.
    @Test func repairsTextOnlyInErrors() throws {
        let cut = "02" + "6572726D736700" + "02000000" + "C300"
        let failed = try WireMessage.reply(payload: payload("00000000" + "00" + "1F000000" + "016F6B00" + "0000000000000000" + cut + "00"))
        #expect(failed["errmsg"] == "\u{FFFD}")
        let succeeded = try payload("00000000" + "00" + "1F000000" + "016F6B00" + "000000000000F03F" + cut + "00")
        #expect(throws: DBError.self) { try WireMessage.reply(payload: succeeded) }
    }
}

/// Whole logins, byte for byte. SCRAM-SHA-256 is the example of https://www.rfc-editor.org/rfc/rfc7677#section-3. For
/// SCRAM-SHA-1, which takes an MD5 hash as the password, both sides come from RFC 5802 in a script that does not use this app's code.
struct LoginTests {
    struct Conversation: Sendable {
        let mechanism: SCRAMClient.Mechanism
        var username = "user", password = "pencil"
        let nonce, start, first, proof, final: String
    }

    static let conversations = [
        Conversation(
            mechanism: .sha1, username: "mar=ta,1", password: "correcto-caballo", nonce: "Zk9sB3tPq7wLxN2v",
            start: "biwsbj1tYXI9M0R0YT0yQzEscj1aazlzQjN0UHE3d0x4TjJ2",
            first: "cj1aazlzQjN0UHE3d0x4TjJ2SGM0bVI4eVQscz1BQkVpTTBSVlpuZUltYXE3ek4zdS93PT0saT01MDAw",
            proof: "Yz1iaXdzLHI9Wms5c0IzdFBxN3dMeE4ydkhjNG1SOHlULHA9WXFsZ2c1M1prMU9oc29OU2c5blJzMjdQcno0PQ==",
            final: "dj1CWG1MQm5SUnpuYmpqMVhmZTJsZGQ2a240YTg9"),
        Conversation(
            mechanism: .sha256, nonce: "rOprNGfwEbeRWgbNEkqO", start: "biwsbj11c2VyLHI9ck9wck5HZndFYmVSV2diTkVrcU8=",
            first: "cj1yT3ByTkdmd0ViZVJXZ2JORWtxTyVodllEcFdVYTJSYVRDQWZ1eEZJbGopaE5sRiRrMCxzPVcyMlphSjBTTlk3c29Fc1VFamI2Z1E9PSxpPTQwOTY=",
            proof: "Yz1iaXdzLHI9ck9wck5HZndFYmVSV2diTkVrcU8laHZZRHBXVWEyUmFUQ0FmdXhGSWxqKWhObEYkazAscD1kSHpiWmFwV0lrNGpVaE4rVXRlOXl0YWc5empmTUhnc3FtbWl6N0FuZFZRPQ==",
            final: "dj02cnJpVFJCaTIzV3BSUi93dHVwK21NaFVaVW4vZEI1bkxUSlJzamw5NUc0PQ=="),
    ]

    private func login(_ conversation: Conversation, final: String? = nil) async throws -> [MongoDocument] {
        let server = try await FakeServer { request in
            let payload = request.name == "saslStart" ? conversation.first : final ?? conversation.final
            return .reply(["conversationId": 1, "payload": .binary(Data(base64Encoded: payload) ?? Data(), subtype: 0),
                           "done": .bool(request.name == "saslContinue"), "ok": 1])
        }
        let stream = try await ByteStream.connect(to: server.endpoint, tls: TLSConfig(mode: .disable), tlsServerName: "")
        let login = MongoLogin(username: conversation.username, source: "admin", mechanism: conversation.mechanism, nonce: conversation.nonce)
        try await login.run(on: MongoSocket(stream), password: conversation.password)
        return server.requests.map(\.command)
    }

    @Test(arguments: conversations) func matchesTheExchange(_ conversation: Conversation) async throws {
        let commands = try await login(conversation)
        let (start, proof) = (Data(base64Encoded: conversation.start) ?? Data(), Data(base64Encoded: conversation.proof) ?? Data())
        #expect(commands == [
            ["saslStart": 1, "mechanism": .string(conversation.mechanism.rawValue), "payload": .binary(start, subtype: 0),
             "options": ["skipEmptyExchange": true], "$db": "admin"],
            ["saslContinue": 1, "conversationId": 1, "payload": .binary(proof, subtype: 0), "$db": "admin"],
        ])
    }

    @Test(arguments: conversations) func refusesAServerWithoutTheSecret(_ conversation: Conversation) async throws {
        let forged = Data("v=AAAAAAAAAAAAAAAAAAAAAAAAAAA=".utf8).base64EncodedString()
        #expect(await failure({ try await login(conversation, final: forged) })?.kind == .authentication)
    }

    @Test func logsInWithBothMechanisms() async throws {
        for mechanisms in [["SCRAM-SHA-1"], ["SCRAM-SHA-256"], ["SCRAM-SHA-1", "SCRAM-SHA-256"]] {
            for needsEmptyExchange in [false, true] {
                let user = FakeDatabase.User(name: "a=n,a", mechanisms: mechanisms, needsEmptyExchange: needsEmptyExchange)
                let server = try await FakeDatabase(user: user).start()
                let session = try await connect(server, username: user.name, password: user.password, database: nil)
                try await session.ping()
                let used = server.requests.first { $0.name == "saslStart" }?.command["mechanism"]?.stringValue
                #expect(used == (mechanisms.contains("SCRAM-SHA-256") ? "SCRAM-SHA-256" : "SCRAM-SHA-1"))
                await session.close()
            }
        }
    }

    private static let sources: [([String: String], String?, String)] = [
        (["authSource": "users"], "shop", "users"), ([:], "shop", "shop"), ([:], nil, "admin"), (["authsource": "users"], nil, "users"),
    ]
    /// Option, else database, else admin.
    @Test(arguments: sources)
    func authenticationSource(options: [String: String], database: String?, expected: String) async throws {
        let user = FakeDatabase.User(source: expected)
        let server = try await FakeDatabase(user: user).start()
        let session = try await connect(server, username: user.name, password: user.password, database: database, options: options)
        #expect(server.requests.filter { $0.name.hasPrefix("sasl") }.allSatisfy { $0.database == expected })
        await session.close()
    }

    @Test func wrongPasswordSaysNothingAboutIt() async throws {
        let server = try await FakeDatabase(user: .init()).start()
        let error = await failure { try await connect(server, username: "ana", password: "hunter2", database: nil) }
        #expect(error?.kind == .authentication)
        #expect(error?.message.contains("admin") == true && error?.message.contains("hunter2") == false)
    }

    /// Atlas has a code of its own for what other servers call AuthenticationFailed.
    @Test func wrongPasswordInAtlas() async throws {
        let database = FakeDatabase(user: .init())
        await database.override("saslStart", .reply(["ok": 0, "code": 8000, "codeName": "AtlasError", "errmsg": "bad auth : authentication failed"]))
        let error = await failure { try await connect(try await database.start(), username: "ana", password: "hunter2", database: nil) }
        #expect(error == .authentication("The server rejected the user or the password. The user was looked up in the database “admin” (authSource)."))
    }

    @Test func missingPasswordAndUnknownMechanism() async throws {
        let server = try await FakeDatabase(user: .init()).start()
        #expect(await failure { try await connect(server, username: "ana") } == .authentication("The connection has a user but no password."))
        #expect(await failure({ try await connect(server, username: "ana", password: "x", options: ["authMechanism": "MONGODB-AWS"]) })?.kind == .unsupported)
        #expect(server.connectionCount == 0)
    }
}
