import DBCore
import Foundation
import Testing
@testable import DBSQLite

@Suite struct ValueTests {
    let folder: Folder
    init() throws { folder = try Folder() }

    @Test func aValueHasTheClassThatItWasStoredWith() async throws {
        let path = try makeFile(folder, """
            CREATE TABLE t (n INTEGER, v);
            INSERT INTO t VALUES (1, 1), (2, 1.0), (3, '1'), (4, X'31'), (5, NULL), (6, 9223372036854775807), (7, -9223372036854775808), (8, 9e999), (9, ''), (10, X'');
            INSERT INTO t VALUES ('not a number', 5);
            """)
        let result = try await open(path).one("SELECT v FROM t WHERE typeof(n) = 'integer' ORDER BY n")
        #expect(result.rows.map(\.[0]) == [.int(1), .double(1), .text("1"), .bytes(Data("1".utf8)), .null, .int(.max), .int(.min), .double(.infinity), .text(""), .bytes(Data())])
        #expect(try await open(path).value("SELECT n FROM t WHERE v = 5") == .text("not a number"))
    }

    @Test func textKeepsItsZerosAndIsBytesWhenItIsNotUTF8() async throws {
        let path = try makeFile(folder, "CREATE TABLE t (v TEXT); INSERT INTO t VALUES (CAST(X'610062' AS TEXT)), (CAST(X'61FF62' AS TEXT)), ('ñ 😀');")
        let result = try await open(path).one("SELECT v FROM t ORDER BY rowid")
        #expect(result.rows.map(\.[0]) == [.text("a\0b"), .bytes(Data([0x61, 0xFF, 0x62])), .text("ñ 😀")])
        #expect(result.notices.contains("Some text is not UTF-8, so it is shown as bytes."))
    }

    @Test func readsAFileInUTF16() async throws {
        let path = try makeFile(folder, "PRAGMA encoding = 'UTF-16le'; CREATE TABLE \"caño\" (v TEXT); INSERT INTO \"caño\" VALUES ('ñandú 😀');")
        let session = try await open(path, .agent(readOnly: true))
        #expect(try await session.value("SELECT v FROM caño") == .text("ñandú 😀"))
        #expect(try await session.listObjects(schema: nil).map(\.ref.name) == ["caño"])
    }

    @Test func columnsHaveTheirDeclaredTypeOrTheOneOfTheirValues() async throws {
        let path = try makeFile(folder, """
            CREATE TABLE t (a INTEGER, b VARCHAR(20), c BOOLEAN, d DATETIME, e DECIMAL(10, 2), f BLOB, g JSON, h, i STRING);
            INSERT INTO t VALUES (1, 'x', 1, '2026-01-01', 1.5, X'00', '{}', 1, 's');
            """)
        let session = try await open(path)
        let table = try await session.one("SELECT * FROM t")
        #expect(table.columns.map(\.kind) == [.integer, .text, .boolean, .temporal, .decimal, .binary, .json, .integer, .other])
        #expect(table.columns.map(\.typeName) == ["INTEGER", "VARCHAR(20)", "BOOLEAN", "DATETIME", "DECIMAL(10, 2)", "BLOB", "JSON", "", "STRING"])
        #expect(table.rows[0][2] == .int(1))
        let mixed = try await session.one("SELECT column1, column2, 'a', NULL FROM (VALUES (1, 1), (2.5, 'x'))")
        #expect(mixed.columns.map(\.kind) == [.decimal, .other, .text, .other])
    }

    @Test func limitsTheRowsAndSaysIt() async throws {
        let path = try makeFile(folder, "CREATE TABLE t (v); INSERT INTO t VALUES (1), (2), (3);")
        let session = try await open(path, .agent(readOnly: true))
        let cut = try await session.one("SELECT v FROM t", rowLimit: 2)
        #expect(cut.rows.count == 2 && cut.isTruncated)
        let whole = try await session.one("SELECT v FROM t", rowLimit: 3)
        #expect(whole.rows.count == 3 && !whole.isTruncated)
        #expect(try await session.one("SELECT v FROM t", rowLimit: 0).rows.isEmpty)
    }

    /// The query never ends, and each of its rows is a megabyte.
    @Test func limitsTheMemoryOfAResult() async throws {
        var tuning = SQLiteSession.Tuning()
        tuning.agentResultBytes = 8 << 20
        let session = try await open(try makeFile(folder, "CREATE TABLE t (v)"), .agent(readOnly: true), tuning: tuning)
        let result = try await session.one("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT zeroblob(1000000) FROM n")
        #expect(result.isTruncated && result.rows.count == 8)
        #expect(result.notices == ["The result was cut at 8 MB."])
        // One value that does not fit in the limits of SQLite.
        #expect(await message { _ = try await session.one("SELECT zeroblob(100000000)") } == "The statement, or one of its values, is larger than this app accepts. (SQLITE_TOOBIG)")
    }

    @Test func literalsGiveBackTheSameValue() async throws {
        let session = try await open(try makeFile(folder, "CREATE TABLE t (v)"))
        var numbers: [Double] = [0, -0.5, 0.1, 1e20, 1e-5, 5e-324, .greatestFiniteMagnitude, .leastNormalMagnitude, 123_456_789.123_456_79, .infinity, -.infinity]
        var generator = SystemRandomNumberGenerator()
        while numbers.count < 2_000 {
            let number = Double(bitPattern: generator.next())
            if number.isFinite { numbers.append(number) }
        }
        let values: [DBValue] = numbers.map(DBValue.double) + [
            .int(.min), .int(.max), .null, .text(""), .text("it's"), .text("'''"), .text("a\0b"), .text("line\nline\r\t\\n"), .text("'\u{301}"), .bytes(Data()), .bytes(Data([0, 255])),
        ]
        for chunk in stride(from: 0, to: values.count, by: 500).map({ values[$0..<min($0 + 500, values.count)] }) {
            let row = try await session.one("SELECT " + chunk.map(SQLiteLiteral.text).joined(separator: ", ")).rows[0]
            #expect(row == Array(chunk))
        }
        #expect(SQLiteLiteral.text(Double.nan) == "NULL")
    }

    /// The same literals, made by SQLite for the transports that lose the class of a value.
    @Test func theExpressionOfALiteralIsRight() async throws {
        let path = try makeFile(folder, """
            CREATE TABLE t (v);
            INSERT INTO t VALUES (NULL), (1), (1.0), (0.1), ('1'), ('it''s'), (CAST(X'610062' AS TEXT)), (X'00FF'), (9223372036854775807);
            """)
        let session = try await open(path)
        let literals = try await session.one("SELECT \(SQLiteLiteral.expression(of: "\"v\"")) FROM t ORDER BY rowid").rows.map { try #require($0[0].displayText) }
        let back = try await session.one("SELECT " + literals.joined(separator: ", ")).rows[0]
        #expect(back == (try await session.one("SELECT v FROM t ORDER BY rowid").rows.map(\.[0])))
    }
}
