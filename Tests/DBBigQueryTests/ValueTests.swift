import DBCore
@testable import DBBigQuery
import Foundation
import Testing

@Suite("BigQuery: values", .timeLimit(.minutes(1))) struct ValueTests {
    private func read(_ fields: String, _ rows: [String]) async throws -> ResultSet {
        let desk = try Desk { $0.statements["SELECT v"] = Statement(fields: fields, rows: rows) }
        return try #require(try await desk.connect(agent).execute("SELECT v", options: ExecuteOptions()).first)
    }

    /// One column of `type` with `value`, which is JSON.
    private func value(_ type: String, _ value: String, _ more: String = "") async throws -> DBValue {
        try #require(try await read(#"[{"name":"v","type":"\#(type)"\#(more)}]"#, [#"{"f":[{"v":\#(value)}]}"#]).rows.first?.first)
    }

    @Test(arguments: [
        ("INTEGER", "9223372036854775807", DBValue.int(.max)), ("INT64", "-5", .int(-5)), ("INTEGER", "9223372036854775808", .decimal("9223372036854775808")),
        ("FLOAT", "1.5", .double(1.5)), ("FLOAT64", "-Infinity", .double(-.infinity)), ("FLOAT", "1E-7", .double(1e-7)),
        ("NUMERIC", "12345678901234567890.123456789", .decimal("12345678901234567890.123456789")), ("BIGNUMERIC", "0.1", .decimal("0.1")),
        ("BOOLEAN", "true", .bool(true)), ("BOOL", "false", .bool(false)), ("STRING", "ñandú 🦆", .text("ñandú 🦆")), ("BYTES", "AP8=", .bytes(Data([0, 255]))), ("BYTES", "?", .text("?")),
        ("DATE", "2026-02-28", .temporal("2026-02-28")), ("DATETIME", "2026-02-28T03:04:05.000006", .temporal("2026-02-28T03:04:05.000006")), ("TIME", "03:04:05", .temporal("03:04:05")),
        ("TIMESTAMP", "1766361600000000", .temporal("2025-12-22 00:00:00 UTC")), ("TIMESTAMP", "-1", .temporal("1969-12-31 23:59:59.999999 UTC")),
        ("TIMESTAMP", "-62135596800000000", .temporal("0001-01-01 00:00:00 UTC")), ("TIMESTAMP", "253402300799999999", .temporal("9999-12-31 23:59:59.999999 UTC")),
        ("TIMESTAMP", "951782400000000", .temporal("2000-02-29 00:00:00 UTC")), ("TIMESTAMP", "9223372036854775807", .temporal("9223372036854775807")),
        ("TIMESTAMP", "1.7663616005E9", .temporal("2025-12-22 00:00:00.500000 UTC")), ("TIMESTAMP", "nonsense", .temporal("nonsense")),
        ("INTERVAL", "1-2 3 4:5:6.7", .text("1-2 3 4:5:6.7")), ("GEOGRAPHY", "POINT(1 2)", .text("POINT(1 2)")), ("SOMETHING", "new", .text("new")),
    ])
    func scalars(_ type: String, _ text: String, _ expected: DBValue) async throws { #expect(try await value(type, "\"\(text)\"") == expected) }

    @Test func others() async throws {
        #expect(try await value("STRING", "null") == .null)
        #expect(try await value("JSON", #""{\"a\": [1, null]}""#) == .json(#"{"a": [1, null]}"#))
        guard case .double(let number) = try await value("FLOAT", #""NaN""#) else { Issue.record("not a number"); return }
        #expect(number.isNaN)
        #expect(try await value("RANGE", #""[1704067200000000, UNBOUNDED)""#, #","rangeElementType":{"type":"TIMESTAMP"}"#) == .text("[2024-01-01 00:00:00 UTC, UNBOUNDED)"))
        #expect(try await value("RANGE", #""[2026-01-01, 2026-02-01)""#, #","rangeElementType":{"type":"DATE"}"#) == .text("[2026-01-01, 2026-02-01)"))
    }

    @Test func arraysAndStructsAreJSON() async throws {
        let fields = """
            [{"name":"tags","type":"STRING","mode":"REPEATED"},
             {"name":"items","type":"RECORD","mode":"REPEATED","fields":[{"name":"sku","type":"STRING"},{"name":"amount","type":"NUMERIC","precision":"10","scale":"2"},
              {"name":"at","type":"TIMESTAMP"},{"name":"raw","type":"BYTES"},{"name":"extra","type":"JSON"},{"name":"sizes","type":"INTEGER","mode":"REPEATED"}]},
             {"name":"home","type":"RECORD","fields":[{"name":"a\\"b","type":"FLOAT"},{"name":"in","type":"RECORD","fields":[{"name":"ok","type":"BOOLEAN"}]}]}]
            """
        let row = #"""
            {"f":[{"v":[{"v":"a"},{"v":"q\"\n"},{"v":null}]},
             {"v":[{"v":{"f":[{"v":"x"},{"v":"1.50"},{"v":"0"},{"v":"AP8="},{"v":"{\"k\":1}"},{"v":[{"v":"1"},{"v":"2"}]}]}},{"v":{"f":[{"v":null},{"v":null},{"v":null},{"v":null},{"v":"{broken"},{"v":[]}]}}]},
             {"v":{"f":[{"v":"NaN"},{"v":{"f":[{"v":"true"}]}}]}}]}
            """#
        let result = try await read(fields, [row, #"{"f":[{"v":[]},{"v":[]},{"v":null}]}"#])
        #expect(result.columns.map(\.typeName) == ["ARRAY<STRING>", "ARRAY<STRUCT<sku STRING, amount NUMERIC(10, 2), at TIMESTAMP, raw BYTES, extra JSON, sizes ARRAY<INT64>>>", "STRUCT<a\"b FLOAT64, in STRUCT<ok BOOL>>"])
        #expect(result.columns.map(\.kind) == [.array, .array, .json])
        #expect(result.rows[0] == [
            .json(#"["a", "q\"\n", null]"#),
            .json(#"[{"sku": "x", "amount": 1.50, "at": "1970-01-01 00:00:00 UTC", "raw": "AP8=", "extra": {"k":1}, "sizes": [1, 2]}, {"sku": null, "amount": null, "at": null, "raw": null, "extra": "{broken", "sizes": []}]"#),
            .json(#"{"a\"b": "NaN", "in": {"ok": true}}"#),
        ])
        #expect(result.rows[1] == [.json("[]"), .json("[]"), .null])
        for case .json(let text) in result.rows[0] { #expect((try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil) }
    }

    /// A server that does not do what it says.
    @Test(arguments: [
        (#"[{"name":"v","type":"STRING"}]"#, #"{"f":[]}"#), (#"[{"name":"v","type":"STRING"}]"#, #"{"f":[{"v":"a"},{"v":"b"}]}"#), (#"[{"name":"v","type":"STRING"}]"#, "[]"),
        (#"[{"name":"v","type":"STRING"}]"#, #"{"f":[{"v":{"f":[]}}]}"#), (#"[{"name":"v","type":"RECORD","fields":[{"name":"a","type":"STRING"}]}]"#, #"{"f":[{"v":"text"}]}"#),
        (#"[{"name":"v","type":"STRING","mode":"REPEATED"}]"#, #"{"f":[{"v":"text"}]}"#), (#"[{"name":"v","type":"STRING"}]"#, #"{"f":[{"v":"# + String(repeating: "[", count: 400) + String(repeating: "]", count: 400) + "}]}"),
    ])
    func rowsThatDoNotMatch(_ fields: String, _ row: String) async throws {
        guard case .protocolViolation = await failure({ try await read(fields, [row]) }) else { Issue.record("it was accepted"); return }
    }

    @Test func aTypeWithoutEnd() async throws {
        var fields = #"[{"name":"v","type":"STRING"}]"#
        for _ in 0..<120 { fields = #"[{"name":"v","type":"RECORD","fields":\#(fields)}]"# }
        guard case .protocolViolation = await failure({ try await read(fields, []) }) else { Issue.record("it was accepted"); return }
    }

    /// The days of four centuries, against the calendar of Foundation.
    @Test func everyDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        for day in stride(from: -73_000, to: 73_000, by: 13) {
            let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(day) * 86_400))
            let expected = String(format: "%04d-%02d-%02d 12:34:56 UTC", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            #expect(TimestampText.string(microseconds: (Int64(day) * 86_400 + 45_296) * 1_000_000) == expected)
        }
    }
}
