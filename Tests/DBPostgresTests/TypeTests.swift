import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct TypeTests {
    struct Example: Sendable {
        var column: FakeColumn
        var text: String
        var value: DBValue
        var typeName: String
        var kind: ValueKind
        init(_ oid: Int, _ text: String, _ value: DBValue, _ typeName: String, _ kind: ValueKind, modifier: Int = -1) {
            column = FakeColumn("c", oid, modifier: modifier)
            self.text = text
            self.value = value
            self.typeName = typeName
            self.kind = kind
        }
    }

    /// Texts as PostgreSQL prints them; modifiers as in `format_type`: a length plus 4, and precision and scale in 16 bits each.
    static let examples = [
        Example(OID.bool, "t", .bool(true), "bool", .boolean),
        Example(OID.bool, "f", .bool(false), "bool", .boolean),
        Example(OID.int2, "-32768", .int(-32768), "int2", .integer),
        Example(OID.int8, "-9223372036854775808", .int(.min), "int8", .integer),
        Example(OID.int8, "9223372036854775807", .int(.max), "int8", .integer),
        Example(OID.oid, "4294967295", .int(4_294_967_295), "oid", .integer),
        Example(OID.float8, "1", .decimal("1"), "float8", .decimal),
        Example(OID.float8, "1e+300", .decimal("1e+300"), "float8", .decimal),
        Example(OID.float8, "NaN", .decimal("NaN"), "float8", .decimal),
        Example(OID.numeric, "123456789012345678901234567890.10", .decimal("123456789012345678901234567890.10"), "numeric(32,2)", .decimal, modifier: 32 << 16 | 6),
        Example(OID.numeric, "1200", .decimal("1200"), "numeric(5,-2)", .decimal, modifier: 5 << 16 | 0x7FE + 4),
        Example(OID.money, "$1,234.50", .text("$1,234.50"), "money", .decimal),
        Example(OID.text, "", .text(""), "text", .text),
        Example(OID.varchar, "ñandú 👍", .text("ñandú 👍"), "varchar(255)", .text, modifier: 259),
        Example(OID.bytea, "\\x00ff1F8b", .bytes(Data([0x00, 0xFF, 0x1F, 0x8B])), "bytea", .binary),
        Example(OID.bytea, "\\x", .bytes(Data()), "bytea", .binary),
        Example(OID.bytea, "a\\\\b\\000\\377", .bytes(Data([0x61, 0x5C, 0x62, 0x00, 0xFF])), "bytea", .binary),
        Example(OID.date, "infinity", .temporal("infinity"), "date", .temporal),
        Example(OID.timestamptz, "2024-02-29 23:59:60.123+05:30", .temporal("2024-02-29 23:59:60.123+05:30"), "timestamptz(3)", .temporal, modifier: 3),
        Example(OID.jsonb, "{\"a\": [1, 2.0]}", .json("{\"a\": [1, 2.0]}"), "jsonb", .json),
        Example(OID.uuid, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", .text("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"), "uuid", .uuid),
        Example(OID.int4Array, "{1,NULL,3}", .text("{1,NULL,3}"), "int4[]", .array),
        Example(1560, "101", .text("101"), "bit(3)", .other, modifier: 3),
        // What a server that misbehaves could send stays as text.
        Example(OID.bool, "maybe", .text("maybe"), "bool", .boolean),
        Example(OID.int8, "9223372036854775808", .text("9223372036854775808"), "int8", .integer),
        Example(OID.int4, "-", .text("-"), "int4", .integer),
        Example(OID.int4, "1 2", .text("1 2"), "int4", .integer),
        Example(OID.bytea, "\\x0", .text("\\x0"), "bytea", .binary),
        Example(OID.bytea, "\\9", .text("\\9"), "bytea", .binary),
        Example(OID.bytea, "\\777", .text("\\777"), "bytea", .binary),
    ]

    @Test func readsBuiltInTypesWithoutLosingAnything() async throws {
        let server = try await FakePostgres { _ in .rows(Self.examples.map(\.column), [Self.examples.map(\.text), Self.examples.map { _ in nil }]) }
        for purpose in [SessionPurpose.interactive(readOnly: false), .agent(readOnly: true)] {
            let result = try await server.connect(purpose).execute("SELECT everything", options: .init()).first
            for (index, example) in Self.examples.enumerated() {
                #expect(result?.rows[0][index] == example.value)
                #expect(result?.rows[1][index] == .null)
                #expect(result?.columns[index] == ResultColumn(name: "c", typeName: example.typeName, kind: example.kind))
            }
        }
        #expect(!server.statements.contains { $0.contains("pg_type") })
    }

    /// `BINARY` cursors ignore the text format.
    @Test func showsBinaryValuesAsBytes() async throws {
        let server = try await FakePostgres { _ in .rows([FakeColumn("n", OID.int4, format: 1)], [["\0\0\0\u{7}"]]) }
        let result = try await server.connect().execute("FETCH 1 FROM c", options: .init()).first
        #expect(result?.rows == [[.bytes(Data([0, 0, 0, 7]))]])
        #expect(result?.columns.first?.kind == .binary)
    }

    /// A database with the encoding SQL_ASCII passes on whatever was stored.
    @Test func keepsTextThatIsNotUTF8() async throws {
        let row = Bytes.message("D", Bytes().int16(1).int32(2).raw(Data([0xE9, 0x41])))
        let server = try await FakePostgres { _ in
            .raw(FakeBackend.rowDescription([FakeColumn("a", OID.text)]) + row + Bytes.message("C", Bytes().string("SELECT 1")))
        }
        #expect(try await server.connect().execute("SELECT a", options: .init()).first?.rows == [[.bytes(Data([0xE9, 0x41]))]])
    }

    // MARK: Types of the database

    /// OID, name, `typtype`, `typcategory`, base.
    private static func answer(_ text: String) -> Reply {
        guard text.contains("pg_catalog.pg_type t") else {
            return .rows([FakeColumn("mood", 20001), FakeColumn("moods", 20002), FakeColumn("amount", 20003), FakeColumn("v", 20005), FakeColumn("ci", 20006), FakeColumn("gone", 20009)],
                         [["happy", "{happy,sad}", "42", "[1,2]", "Abc", "?"]])
        }
        let types: [String: [String?]] = [
            "20001": ["20001", "mood", "e", "E", "0"], "20002": ["20002", "_mood", "b", "A", "0"], "20003": ["20003", "cents", "d", "N", "20004"],
            "20004": ["20004", "positive", "d", "N", "20"], "20005": ["20005", "vector", "b", "U", "0"], "20006": ["20006", "citext", "b", "S", "0"],
        ]
        let columns = [FakeColumn("oid", OID.oid), FakeColumn("typname", 19), FakeColumn("typtype", 18), FakeColumn("typcategory", 18), FakeColumn("typbasetype", OID.oid)]
        return .rows(columns, types.filter { text.contains("'\($0.key)'") }.map(\.value))
    }

    @Test func looksUpOtherTypesOnce() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let session = try await server.connect()
        for _ in 0..<2 {
            let result = try await session.execute("SELECT * FROM t", options: .init()).first
            #expect(result?.columns.map(\.typeName) == ["mood", "mood[]", "cents", "vector", "citext", ""])
            #expect(result?.columns.map(\.kind) == [.enumeration, .array, .integer, .other, .text, .other])
            #expect(result?.rows == [[.text("happy"), .text("{happy,sad}"), .int(42), .text("[1,2]"), .text("Abc"), .text("?")]])
        }
        // The second one is for the base of the domain.
        #expect(server.statements.filter { $0.contains("pg_type") }.count == 2)
    }

    /// An error in the lookup would otherwise abort what the user has open.
    @Test func protectsAnOpenTransactionWhileLookingUp() async throws {
        let server = try await FakePostgres { $0.contains("pg_type") ? .error(code: "42501", message: "permission denied for table pg_type") : Self.answer($0) }
        let session = try await server.connect()
        let results = try await session.execute("BEGIN; SELECT * FROM t", options: .init())
        #expect(results.last?.rows.first?.first == .text("happy"))
        #expect(server.statements.suffix(3).map { $0.prefix(9) } == ["SELECT t.", "ROLLBACK ", "RELEASE S"])
        #expect(try await session.execute("COMMIT", options: .init()).first?.commandTag == "COMMIT")
    }
}
