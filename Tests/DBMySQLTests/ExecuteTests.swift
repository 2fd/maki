import DBCore
import Foundation
import Synchronization
import Testing
@testable import DBMySQL

private let text = FakeColumn(name: "name")
private let anyOptions = ExecuteOptions()

@Suite(.timeLimit(.minutes(1))) struct ExecuteTests {
    /// A server that ends result sets with EOF packets, like the ones of old servers.
    private static let classic = FakeServer.allCapabilities & ~(1 << 24)

    private func replay(_ dump: String) -> FakeReply {
        let bytes = [UInt8](hex(dump))
        return .custom { try await $0.write(bytes) }
    }

    /// Written by hand from `page_protocol_com_query_response_text_resultset`.
    @Test func resultSetByteByByte() async throws {
        let answer = replay("""
            01 00 00 01 01 20 00 00 02 03 64 65 66 00 00 00 0a 40 40 68 6f 73 74 6e 61 6d 65 00 0c 21 00 b4
            00 00 00 fd 00 00 1f 00 00 05 00 00 03 fe 00 00 02 00 14 00 00 04 13 64 61 74 61 62 61 73 65 2d
            74 65 73 74 2e 6c 6f 63 61 6c 05 00 00 05 fe 00 00 02 00
            """)
        let server = try await FakeServer(.init(capabilities: Self.classic)) { sql, _ in sql == "SELECT @@hostname" ? answer : nil }
        let results = try await connect(server).execute("SELECT @@hostname;", options: anyOptions)
        #expect(results.count == 1)
        #expect(results[0].columns == [ResultColumn(name: "@@hostname", typeName: "varchar(60)", kind: .text)])
        #expect(results[0].rows == [[.text("database-test.local")]])
        #expect(results[0].affectedRows == nil)
    }

    /// The same for `page_protocol_command_phase_sp`: a procedure with `SELECT 7` and `SELECT 8`.
    @Test func resultSetsOfAProcedureByteByByte() async throws {
        let answer = replay("""
            01 00 00 01 01 17 00 00 02 03 64 65 66 00 00 00 01 37 00 0c 3f 00 01 00 00 00 08 81 00 00 00 00
            05 00 00 03 fe 00 00 0a 00 02 00 00 04 01 37 05 00 00 05 fe 00 00 0a 00 01 00 00 06 01 17 00 00
            07 03 64 65 66 00 00 00 01 38 00 0c 3f 00 01 00 00 00 08 81 00 00 00 00 05 00 00 08 fe 00 00 0a
            00 02 00 00 09 01 38 05 00 00 0a fe 00 00 0a 00 07 00 00 0b 00 02 00 02 00 00 00
            """)
        let server = try await FakeServer(.init(capabilities: Self.classic)) { sql, _ in sql == "CALL both()" ? answer : nil }
        let session = try await connect(server)
        let results = try await session.execute("CALL both()", options: anyOptions)
        #expect(results.map(\.columns) == ["7", "8"].map { [ResultColumn(name: $0, typeName: "bigint", kind: .integer)] })
        #expect(results.map(\.rows) == [[[.int(7)]], [[.int(8)]]])
        try await session.ping()
    }

    @Test(arguments: [FakeServer.allCapabilities, FakeServer.allCapabilities & ~(1 << 24)]) func rowsInBothFormats(capabilities: UInt32) async throws {
        let server = try await FakeServer(.init(capabilities: capabilities)) { sql, _ in
            switch sql {
            case "SELECT name": .rows([text], [["a"], [nil], [""], [.text(String(repeating: "é", count: 40_000))]])
            case "SELECT nothing": .rows([text], [])
            default: nil
            }
        }
        let session = try await connect(server)
        let results = try await session.execute("SELECT name; SELECT nothing", options: anyOptions)
        #expect(results.map(\.rows) == [[[.text("a")], [.null], [.text("")], [.text(String(repeating: "é", count: 40_000))]], []])
        #expect(results.allSatisfy { !$0.isTruncated && $0.notices.isEmpty && $0.commandTag == nil })
        #expect(results[1].columns.map(\.name) == ["name"])
    }

    @Test func statementsRunOneByOneAndAsWritten() async throws {
        let server = try await FakeServer { sql, _ in sql.contains("UPDATE") ? .ok(affected: 3, info: "Rows matched: 3  Changed: 1  Warnings: 0") : nil }
        let session = try await connect(server)
        let results = try await session.execute("-- first\nUPDATE t SET a = ';' ;\n\nDELETE FROM u ; ", options: anyOptions)
        #expect(server.userStatements == ["-- first\nUPDATE t SET a = ';'", "DELETE FROM u"])
        #expect(results.map(\.affectedRows) == [3, 0])
        #expect(results.map(\.commandTag) == ["Rows matched: 3  Changed: 1  Warnings: 0", "OK"])
        #expect(try await session.execute("  -- nothing\n", options: anyOptions).isEmpty)
    }

    @Test func failureStopsTheScriptAndPointsAtTheText() async throws {
        let server = try await FakeServer { sql, _ in
            sql.contains("FORM") ? .error(1064, "You have an error in your SQL syntax; check the manual that corresponds to your MySQL server version for the right syntax to use near 'FORM users' at line 2", state: "42000") : nil
        }
        let session = try await connect(server)
        let script = "DELETE FROM a;\nSELECT 'ñ', *\nFORM users;\nDELETE FROM b"
        guard case .server(let error) = await failure({ try await session.execute(script, options: anyOptions) }) else { Issue.record("no error"); return }
        #expect(error.code == "1064")
        #expect(error.position == "DELETE FROM a;\nSELECT 'ñ', *\n".utf16.count)
        #expect(server.userStatements == ["DELETE FROM a", "SELECT 'ñ', *\nFORM users"])
        #expect(try await session.execute("SELECT 1", options: anyOptions).count == 1, "the session goes on")
    }

    @Test(arguments: [
        ("SELECT * FROM", "near '' at line 1", 13), ("SELECT 1 FROM t\nWHERE\n  x = = 2", "near '= 2' at line 3", 28),
        ("SELECT it's", "near ''s' at line 1", 9), ("SELECT 1", "near 'gone' at line 1", nil), ("SELECT 1", "near '1' at line 7", nil),
        ("SELECT 1", "Table 'a.b' doesn't exist", nil),
    ] as [(String, String, Int?)])
    func syntaxErrorPosition(statement: String, message: String, position: Int?) {
        #expect(SyntaxErrorLocator.position(in: statement, message: "You have an error in your SQL syntax; " + message) == position)
    }

    @Test func warningsBecomeNotices() async throws {
        let server = try await FakeServer { sql, _ in
            switch sql {
            case "SELECT '1a' + 1": .rows([text], [["2"]], warnings: 2)
            case "SHOW WARNINGS LIMIT 50": .rows([text, text, text], [["Warning", "1292", "Truncated incorrect DOUBLE value: '1a'"], ["Note", "1003", "x"]])
            case "SHOW WARNINGS": .rows([text, text, text], [["Note", "1003", "x"]], warnings: 1)
            default: nil
            }
        }
        let session = try await connect(server)
        #expect(try await session.execute("SELECT '1a' + 1", options: anyOptions).first?.notices == ["Warning 1292: Truncated incorrect DOUBLE value: '1a'", "Note 1003: x"])
        #expect(try await session.execute("SHOW WARNINGS", options: anyOptions).first?.rows.count == 1)
        #expect(server.userStatements == ["SELECT '1a' + 1", "SHOW WARNINGS LIMIT 50", "SHOW WARNINGS"], "nothing else is asked without warnings")
    }

    @Test func followsTheDatabaseInUse() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        _ = try await session.execute("USE `archive`", options: anyOptions)
        #expect(await session.currentDatabase == "archive")
        try await session.useDatabase("shop`s")
        #expect(server.statements.contains("USE `shop``s`"))
        #expect(await session.currentDatabase == "shop``s")
    }

    /// Whatever the user sets, the driver keeps reading and sending text the same way.
    @Test func restoresTheSettingsItNeeds() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        let quotes = try await session.execute("SET sql_mode = 'ANSI_QUOTES,STRICT_TRANS_TABLES'", options: anyOptions)
        #expect(server.statements.last == "SET SESSION sql_mode = 'STRICT_TRANS_TABLES'")
        #expect(quotes.first?.notices.count == 1)
        let names = try await session.execute("SET NAMES latin1", options: anyOptions)
        #expect(server.statements.last == "SET NAMES utf8mb4")
        #expect(names.first?.notices == ["This session always uses utf8mb4."])
        #expect(try await session.execute("SET @a = 1", options: anyOptions).first?.notices == [])
    }

    /// A payload that fills its last packet is followed by an empty one (`page_protocol_basic_packets`).
    @Test(arguments: [0xFF_FFFF - 1, 0xFF_FFFF, 0xFF_FFFF + 1]) func statementsOf16MB(size: Int) async throws {
        let server = try await FakeServer { sql, _ in sql.utf8.count > 1000 ? .ok(affected: UInt64(sql.utf8.count)) : nil }
        let session = try await connect(server)
        let start = "INSERT INTO t VALUES ('", end = "')"
        // One byte of the payload is the command.
        let sql = start + String(repeating: "x", count: size - 1 - start.utf8.count - end.utf8.count) + end
        #expect(try await session.send(sql, .user(isRead: false)).first?.affectedRows == UInt64(size - 1))
        try await session.ping()
    }

    @Test func rowsOf16MB() async throws {
        let big = String(repeating: "y", count: 0xFF_FFFF + 100)
        let server = try await FakeServer { sql, _ in sql == "SELECT big" ? .rows([text, text], [[.text(big), "end"], ["small", nil]]) : nil }
        let rows = try await connect(server).execute("SELECT big", options: anyOptions).first?.rows
        #expect(rows?.count == 2)
        #expect(rows?[0] == [.text(big), .text("end")])
        #expect(rows?[1] == [.text("small"), .null])
    }

    /// Calls wait for their turn, so that answers never mix.
    @Test func concurrentCallsRunInOrder() async throws {
        let server = try await FakeServer { sql, _ in
            try await Task.sleep(for: .milliseconds(5))
            return sql.hasPrefix("SELECT 'n") ? .rows([text], [[.text(String(sql.dropFirst(8).dropLast()))]]) : nil
        }
        let session = try await connect(server)
        try await withThrowingTaskGroup(of: (Int, DBValue?).self) { group in
            for index in 0..<20 {
                group.addTask { (index, try await session.execute("SELECT 'n\(index)'", options: ExecuteOptions()).first?.rows.first?.first) }
            }
            for try await (index, value) in group { #expect(value == .text("n\(index)")) }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct TypeTests {
    private struct Example: Sendable, CustomTestStringConvertible {
        var column: FakeColumn
        var wire: FakeValue
        var value: DBValue
        var typeName: String
        var kind: ValueKind
        var testDescription: String { typeName }
    }

    private static let unsigned: UInt16 = 32, zeroFill: UInt16 = 64

    /// Column metadata as MySQL 8 sends it for each type when the results are utf8mb4.
    private static let examples: [Example] = [
        Example(column: .init(name: "c", type: 1, length: 1, characterSet: 63), wire: "2", value: .int(2), typeName: "tinyint(1)", kind: .integer),
        Example(column: .init(name: "c", type: 2, length: 5, characterSet: 63, flags: unsigned), wire: "65535", value: .int(65535), typeName: "smallint unsigned", kind: .integer),
        Example(column: .init(name: "c", type: 9, length: 9, characterSet: 63), wire: "-8388608", value: .int(-8_388_608), typeName: "mediumint", kind: .integer),
        Example(column: .init(name: "c", type: 3, length: 11, characterSet: 63), wire: "-2147483648", value: .int(-2_147_483_648), typeName: "int", kind: .integer),
        Example(column: .init(name: "c", type: 8, length: 20, characterSet: 63), wire: "-9223372036854775808", value: .int(.min), typeName: "bigint", kind: .integer),
        Example(column: .init(name: "c", type: 8, length: 20, characterSet: 63, flags: unsigned), wire: "18446744073709551615", value: .uint(.max), typeName: "bigint unsigned", kind: .integer),
        Example(column: .init(name: "c", type: 3, length: 5, characterSet: 63, flags: unsigned | zeroFill), wire: "00042", value: .decimal("00042"), typeName: "int unsigned", kind: .integer),
        Example(column: .init(name: "c", type: 13, length: 4, characterSet: 63, flags: unsigned | zeroFill), wire: "0000", value: .decimal("0000"), typeName: "year", kind: .integer),
        Example(column: .init(name: "c", type: 246, length: 12, characterSet: 63, decimals: 2), wire: "12345678.90", value: .decimal("12345678.90"), typeName: "decimal(10,2)", kind: .decimal),
        Example(column: .init(name: "c", type: 246, length: 65, characterSet: 63, flags: unsigned), wire: .text(String(repeating: "9", count: 65)), value: .decimal(String(repeating: "9", count: 65)), typeName: "decimal(65,0) unsigned", kind: .decimal),
        Example(column: .init(name: "c", type: 4, length: 12, characterSet: 63, decimals: 31), wire: "1e20", value: .decimal("1e20"), typeName: "float", kind: .decimal),
        Example(column: .init(name: "c", type: 5, length: 22, characterSet: 63, decimals: 31), wire: "0.1", value: .decimal("0.1"), typeName: "double", kind: .decimal),
        Example(column: .init(name: "c", type: 10, length: 10, characterSet: 63), wire: "0000-00-00", value: .temporal("0000-00-00"), typeName: "date", kind: .temporal),
        Example(column: .init(name: "c", type: 12, length: 26, characterSet: 63, decimals: 6), wire: "2026-02-30 23:59:59.000001", value: .temporal("2026-02-30 23:59:59.000001"), typeName: "datetime(6)", kind: .temporal),
        Example(column: .init(name: "c", type: 7, length: 19, characterSet: 63), wire: "2026-01-02 03:04:05", value: .temporal("2026-01-02 03:04:05"), typeName: "timestamp", kind: .temporal),
        Example(column: .init(name: "c", type: 11, length: 10, characterSet: 63), wire: "-838:59:59", value: .temporal("-838:59:59"), typeName: "time", kind: .temporal),
        Example(column: .init(name: "c", type: 16, length: 10, characterSet: 63, flags: unsigned), wire: .bytes([0x02, 0x05]), value: .text("1000000101"), typeName: "bit(10)", kind: .other),
        Example(column: .init(name: "c", type: 16, length: 1, characterSet: 63, flags: unsigned), wire: .bytes([0x01]), value: .text("1"), typeName: "bit(1)", kind: .other),
        Example(column: .init(name: "c", type: 245, length: .max, characterSet: 63), wire: #"{"a": 1}"#, value: .json(#"{"a": 1}"#), typeName: "json", kind: .json),
        Example(column: .init(name: "c", type: 253, length: 1020), wire: "ñandú 🦆", value: .text("ñandú 🦆"), typeName: "varchar(255)", kind: .text),
        Example(column: .init(name: "c", type: 254, length: 144), wire: "abc", value: .text("abc"), typeName: "char(36)", kind: .text),
        Example(column: .init(name: "c", type: 254, length: 16, characterSet: 63), wire: .bytes([0, 1, 255]), value: .bytes(Data([0, 1, 255])), typeName: "binary(16)", kind: .binary),
        Example(column: .init(name: "c", type: 253, length: 20, characterSet: 63), wire: "abc", value: .bytes(Data("abc".utf8)), typeName: "varbinary(20)", kind: .binary),
        Example(column: .init(name: "c", type: 252, length: 65535, characterSet: 63), wire: .bytes([]), value: .bytes(Data()), typeName: "blob", kind: .binary),
        Example(column: .init(name: "c", type: 252, length: .max, characterSet: 63), wire: .bytes([9]), value: .bytes(Data([9])), typeName: "longblob", kind: .binary),
        Example(column: .init(name: "c", type: 252, length: 262_140), wire: "long", value: .text("long"), typeName: "text", kind: .text),
        Example(column: .init(name: "c", type: 252, length: 67_108_860), wire: "long", value: .text("long"), typeName: "mediumtext", kind: .text),
        Example(column: .init(name: "c", type: 254, length: 24, flags: 256), wire: "big", value: .text("big"), typeName: "enum", kind: .enumeration),
        Example(column: .init(name: "c", type: 254, length: 24, flags: 2048), wire: "a,b", value: .text("a,b"), typeName: "set", kind: .enumeration),
        Example(column: .init(name: "c", type: 255, length: .max, characterSet: 63), wire: .bytes([0, 0, 0, 0, 1]), value: .bytes(Data([0, 0, 0, 0, 1])), typeName: "geometry", kind: .binary),
        Example(column: .init(name: "c", type: 6, length: 0, characterSet: 63), wire: nil, value: .null, typeName: "null", kind: .other),
        // The server labels it as text, but it is not valid UTF-8: nothing is replaced.
        Example(column: .init(name: "c", type: 253, length: 40), wire: .bytes([0x61, 0xFF]), value: .bytes(Data([0x61, 0xFF])), typeName: "varchar(10)", kind: .text),
    ]

    @Test func everyType() async throws {
        let examples = Self.examples
        let server = try await FakeServer { sql, _ in
            sql == "SELECT * FROM t" ? .rows(examples.map(\.column), [examples.map(\.wire), Array(repeating: nil, count: examples.count)]) : nil
        }
        let result = try #require(try await connect(server).execute("SELECT * FROM t", options: ExecuteOptions()).first)
        for (index, example) in examples.enumerated() {
            #expect(result.rows[0][index] == example.value, "\(example.typeName)")
            #expect(result.columns[index] == ResultColumn(name: "c", typeName: example.typeName, kind: example.kind))
        }
        #expect(result.rows[1] == Array(repeating: .null, count: examples.count))
    }

    /// What was read can be written back: the literal of each value has the same content.
    @Test func valuesSurviveTheRoundTripToALiteral() throws {
        let dialect = SQLDialect.mysql
        #expect(try dialect.literal(.text("1000000101"), typeName: "bit(10)", kind: .other) == "b'1000000101'")
        #expect(try dialect.literal(.decimal("0000"), typeName: "year", kind: .integer) == "0000")
        #expect(try dialect.literal(.temporal("0000-00-00"), typeName: "date", kind: .temporal) == "'0000-00-00'")
    }
}
