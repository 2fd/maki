@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// Bytes marked “libpq” were captured from psql 17.6 (libpq) talking to `FakePostgres`. The others follow “Message Formats”
/// (https://www.postgresql.org/docs/17/protocol-message-formats.html) field by field.
@Suite struct FrontendMessageTests {
    @Test func startupMatchesLibpq() throws {
        let message = try FrontendMessage.startup([("user", "ana"), ("database", "app"), ("application_name", "psql"), ("client_encoding", "UTF8")])
        #expect(message.hex == """
            00 00 00 4a 00 03 00 00 75 73 65 72 00 61 6e 61 00 64 61 74 61 62 61 73 65 00 61 70 70 00 61 70 70 6c 69 63 61 74 69 6f \
            6e 5f 6e 61 6d 65 00 70 73 71 6c 00 63 6c 69 65 6e 74 5f 65 6e 63 6f 64 69 6e 67 00 55 54 46 38 00 00
            """)
    }

    @Test func queryAndTerminateMatchLibpq() throws {
        #expect(try FrontendMessage.query("SELECT 1, 'x'").hex == "51 00 00 00 12 53 45 4c 45 43 54 20 31 2c 20 27 78 27 00")
        #expect(FrontendMessage.terminate.hex == "58 00 00 00 04")
    }

    @Test func passwordMatchesLibpq() throws {
        #expect(try FrontendMessage.password("s3cret-Pass").hex == "70 00 00 00 10 73 33 63 72 65 74 2d 50 61 73 73 00")
    }

    @Test func saslMessagesMatchLibpq() throws {
        let first = Data("n,,n=,r=6oaluUIa4eQuxNmExv0YFyHE".utf8)
        #expect(try FrontendMessage.saslInitialResponse(mechanism: "SCRAM-SHA-256", first).hex == """
            70 00 00 00 36 53 43 52 41 4d 2d 53 48 41 2d 32 35 36 00 00 00 00 20 6e 2c 2c 6e 3d 2c 72 3d 36 6f 61 6c 75 55 49 61 34 65 \
            51 75 78 4e 6d 45 78 76 30 59 46 79 48 45
            """)
        let final = Data("c=biws,r=6oaluUIa4eQuxNmExv0YFyHEserverpart,p=RFhWjCeg5IA5XCb1KDbgX46HK5tsvkLMxAlhSug1bdU=".utf8)
        #expect(try FrontendMessage.saslResponse(final).hex.hasPrefix("70 00 00 00 5e 63 3d 62 69 77 73 2c 72 3d 36 6f"))
    }

    /// libpq sends `SELECT 1 ` through `\bind` as Parse, Bind, Describe, Execute and Sync. This client differs in two places that
    /// the documentation allows: no result formats (“zero to indicate … that the result columns should all use the default format”),
    /// and a Close of the portal, with the layout that libpq uses for Describe.
    @Test func extendedQueryFollowsLibpq() throws {
        let parse = "50 00 00 00 11 00 53 45 4c 45 43 54 20 31 20 00 00 00"
        let bind = "42 00 00 00 0c 00 00 00 00 00 00 00 00"
        let describe = "44 00 00 00 06 50 00"
        let execute = "45 00 00 00 09 00 00 00 00 65"
        let close = "43 00 00 00 06 50 00"
        let sync = "53 00 00 00 04"
        #expect(try FrontendMessage.extendedQuery("SELECT 1 ", maximumRows: 101).hex == [parse, bind, describe, execute, close, sync].joined(separator: " "))
    }

    /// “CancelRequest: Int32(16), Int32(80877102), Int32 process ID, Int32 secret key.” “SSLRequest: Int32(8), Int32(80877103).”
    @Test func requestsWithoutTypeFollowTheDocumentation() throws {
        let key = BackendKey(processID: 4001, secret: Data(hex: "de ad be ef"))
        #expect(try FrontendMessage.cancelRequest(key) == Bytes().int32(16).int32(80877102).int32(4001).raw(Data(hex: "de ad be ef")).data)
        #expect(FrontendMessage.sslRequest == Bytes().int32(8).int32(80877103).data)
    }

    @Test func copyFailFollowsTheDocumentation() throws {
        #expect(try FrontendMessage.copyFail("no") == Bytes.message("f", Bytes().string("no")))
    }

    @Test func aZeroByteNeverHidesTheRestOfAText() {
        #expect(throws: DBError.self) { try FrontendMessage.query("SELECT 1\0; DROP TABLE t") }
        #expect(throws: DBError.self) { try FrontendMessage.extendedQuery("SELECT 1\0", maximumRows: 0) }
        #expect(throws: DBError.self) { try FrontendMessage.password("a\0b") }
    }
}
