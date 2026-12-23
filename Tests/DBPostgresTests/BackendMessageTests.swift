@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// Contents and lengths come from the traces that PostgreSQL keeps of its own server:
/// https://github.com/postgres/postgres/tree/REL_17_STABLE/src/test/modules/libpq_pipeline/traces
/// In them, `B 11 DataRow 1 1 '1'` is a message of 11 bytes, without its type, with one column of one byte.
@Suite struct BackendMessageTests {
    private func decode(_ data: Data) throws -> [BackendMessage] {
        var buffer = FrameBuffer(), messages: [BackendMessage] = []
        // One byte at a time: the cuts of the network must not matter.
        for byte in data {
            buffer.append(Data([byte]))
            while let frame = try buffer.next() { messages.append(try BackendMessage(type: frame.type, body: frame.body)) }
        }
        return messages
    }

    /// simple_pipeline.trace
    @Test func readsTheAnswerToAPipelinedSelect() throws {
        let answer = Data(hex: """
            31 00 00 00 04
            32 00 00 00 04
            54 00 00 00 21 00 01 3f 63 6f 6c 75 6d 6e 3f 00 00 00 00 00 00 00 00 00 00 17 00 04 ff ff ff ff 00 00
            44 00 00 00 0b 00 01 00 00 00 01 31
            43 00 00 00 0d 53 45 4c 45 43 54 20 31 00
            5a 00 00 00 05 49
            """)
        let messages = try decode(answer)
        #expect(messages.count == 6)
        guard messages.count == 6, case .progress = messages[0], case .progress = messages[1], case .rowDescription(let fields) = messages[2],
              case .dataRow(let row) = messages[3], case .commandComplete(let tag) = messages[4], case .readyForQuery(let status) = messages[5]
        else { throw TestFailure("wrong messages: \(messages)") }
        #expect(fields == [FieldDescription(name: "?column?", typeOID: 23, typeModifier: -1, isBinary: false)])
        #expect(try DataRow.read(row, columnCount: 1) { _, bytes in bytes.map { Array($0) } } == [[0x31]])
        #expect(tag == "SELECT 1")
        #expect(status == .idle)
    }

    /// prepared.trace: `RowDescription 4 "?column?" … 4 -1 0 "?column?" … 65535 -1 0 "numeric" … 65535 -1 0 "interval" … 16 -1 0`,
    /// 113 bytes long. 65535 is a type size of -1.
    @Test func readsSeveralColumns() throws {
        let body = Bytes().int16(4)
            .string("?column?").int32(0).int16(0).int32(23).int16(4).int32(-1).int16(0)
            .string("?column?").int32(0).int16(0).int32(25).int16(-1).int32(-1).int16(0)
            .string("numeric").int32(0).int16(0).int32(1700).int16(-1).int32(-1).int16(0)
            .string("interval").int32(0).int16(0).int32(1186).int16(16).int32(-1).int16(0)
        #expect(body.data.count + 4 == 113)
        guard case .rowDescription(let fields)? = try decode(Bytes.message("T", body)).first else { throw TestFailure("not a description") }
        #expect(fields.map(\.name) == ["?column?", "?column?", "numeric", "interval"])
        #expect(fields.map(\.typeOID) == [23, 25, 1700, 1186])
    }

    /// prepared.trace: `ErrorResponse S "ERROR" V "ERROR" C "34000" M "portal "cursor_one" does not exist" F "SSSS" L "SSSS" R "SSSS" \x00`
    @Test func readsAnError() throws {
        let body = Bytes().byte("S").string("ERROR").byte("V").string("ERROR").byte("C").string("34000")
            .byte("M").string("portal \"cursor_one\" does not exist").byte("F").string("portalmem.c").byte("L").string("421")
            .byte("R").string("PortalLookup").byte("P").string("7").int8(0)
        guard case .error(let report)? = try decode(Bytes.message("E", body)).first else { throw TestFailure("not an error") }
        #expect(report.error { $0 } == ServerError(message: "portal \"cursor_one\" does not exist", code: "34000", position: 7))
        #expect(!report.isFatal)
    }

    @Test func readsAuthenticationRequests() throws {
        let messages = try decode(Data(hex: "52 00 00 00 08 00 00 00 00") + Data(hex: "52 00 00 00 08 00 00 00 03")
            + Data(hex: "52 00 00 00 0c 00 00 00 05 01 02 03 04")
            + Bytes.message("R", Bytes().int32(10).string("SCRAM-SHA-256-PLUS").string("SCRAM-SHA-256").int8(0)))
        guard messages.count == 4, case .authentication(.ok) = messages[0], case .authentication(.cleartextPassword) = messages[1],
              case .authentication(.md5Password(let salt)) = messages[2], case .authentication(.sasl(let mechanisms)) = messages[3]
        else { throw TestFailure("wrong messages: \(messages)") }
        #expect(salt == Data([1, 2, 3, 4]))
        #expect(mechanisms == ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"])
    }

    /// “Before protocol 3.2 it was always 4 bytes”; later the key has up to 256.
    @Test(arguments: [4, 32, 256]) func readsKeysOfAnyLength(count: Int) throws {
        let secret = Data(repeating: 7, count: count)
        guard case .backendKey(let key)? = try decode(Bytes.message("K", Bytes().int32(77).raw(secret))).first else { throw TestFailure("not a key") }
        #expect(key == BackendKey(processID: 77, secret: secret))
    }

    @Test(arguments: [
        Data(hex: "5a 00 00 00 05 58"),                               // Unknown transaction status.
        Data(hex: "5a 00 00 00 03"),                                  // A length that does not cover itself.
        Data(hex: "5a ff ff ff ff"),
        Data(hex: "44 7f ff ff ff 00 01"),                            // 2 GB row.
        Data(hex: "43 00 00 00 06 41 42"),                            // String without its end.
        Data(hex: "4b 00 00 00 0b 00 00 00 01 01 02 03"),             // Key too short.
        Data(hex: "54 00 00 00 06 ff ff"),                            // Negative number of columns.
        Data(hex: "54 00 00 00 08 7f ff 61 00"),                      // More columns than bytes.
        Data(hex: "45 00 00 00 07 53 41 00"),                         // Error without its terminator.
        Data(hex: "52 00 00 00 0a 00 00 00 05 01 02"),                // Short salt.
        Data(hex: "57 00 00 00 07 00 00 00"),                         // CopyBothResponse, only for replication.
        Data(hex: "7e 00 00 00 04"),                                  // No such message.
    ]) func rejectsMalformedMessages(data: Data) {
        #expect(throws: DBError.self) { try decode(data) }
    }

    @Test(arguments: [
        "00 02 00 00 00 01 31",                      // Fewer columns than announced.
        "00 01 00 00 00 05 31",                      // Value longer than the message.
        "00 01 ff ff ff fe",                         // Length -2.
        "00 01 00 00 00 01 31 32",                   // Bytes left over.
        "00",
        "",
    ]) func rejectsMalformedRows(hex: String) {
        #expect(throws: DBError.self) { try DataRow.read(ArraySlice(Data(hex: hex)), columnCount: 1) { $1?.count } }
    }

    @Test func survivesRandomBytes() {
        var generator = Xorshift(seed: 0x5EED)
        for _ in 0..<20_000 {
            var buffer = FrameBuffer()
            let type = "RKSZTDCIsENAGHd123nctv".utf8.randomElement(using: &generator) ?? 0
            let body = (0..<Int.random(in: 0...40, using: &generator)).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
            buffer.append(Data([type]) + Bytes().int32(body.count + 4).data + body)
            do {
                guard let frame = try buffer.next() else { Issue.record("no frame"); return }
                if case .dataRow(let row) = try BackendMessage(type: frame.type, body: frame.body) { _ = try DataRow.read(row, columnCount: 3) { $1 } }
            } catch {
                // Only `DBError` can get here; what matters is that nothing crashes or hangs.
                continue
            }
        }
    }
}

struct Xorshift: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
