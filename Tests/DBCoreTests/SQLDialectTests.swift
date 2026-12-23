import DBCore
import Foundation
import Testing

/// Reads literals the way each server does, to prove that nothing in a value gets out of its quotes.
enum LiteralReader {
    /// The text a server would store, or `nil` when the statement is not exactly one string literal.
    static func read(_ sql: String, dialect: SQLDialect, noBackslashEscapes: Bool = false) -> String? {
        var scalars = Array(sql.unicodeScalars)[...]
        var backslashes = dialect == .mysql && !noBackslashEscapes
        if dialect == .postgres, scalars.first == "E" { scalars.removeFirst(); backslashes = true }
        guard scalars.popFirst() == "'" else { return nil }
        var result = String.UnicodeScalarView()
        while let scalar = scalars.popFirst() {
            if scalar == "\\", backslashes {
                guard let next = scalars.popFirst() else { return nil }
                switch next {
                case "0": result.append("\0")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "Z": result.append("\u{1A}")
                default: result.append(next)
                }
            } else if scalar == "'" {
                guard scalars.first == "'" else { return scalars.isEmpty ? String(result) : nil }
                scalars.removeFirst()
                result.append("'")
            } else {
                result.append(scalar)
            }
        }
        return nil
    }
}

@Suite("SQL dialect")
struct SQLDialectTests {
    let postgres = SQLDialect.postgres
    let mysql = SQLDialect.mysql

    @Test func onlySQLEnginesHaveADialect() {
        #expect(SQLDialect(engine: .postgres) == .postgres)
        #expect(SQLDialect(engine: .mysql) == .mysql)
        #expect([Engine.redis, .memcached, .mongodb].allSatisfy { SQLDialect(engine: $0) == nil })
    }

    @Test func identifiers() {
        #expect(postgres.quotedIdentifier("Order Items") == #""Order Items""#)
        #expect(postgres.quotedIdentifier(#"a"; DROP TABLE x; --"#) == #""a""; DROP TABLE x; --""#)
        #expect(postgres.quotedIdentifier("a`b") == #""a`b""#)
        #expect(mysql.quotedIdentifier("a`; DROP TABLE x; --") == "`a``; DROP TABLE x; --`")
        #expect(mysql.quotedIdentifier(#"a"b"#) == #"`a"b`"#)
        #expect(postgres.quotedName(of: ObjectRef(schema: "my.schema", name: "t")) == #""my.schema"."t""#)
        #expect(mysql.quotedName(of: ObjectRef(name: "t")) == "`t`")
        #expect(!postgres.quotedIdentifier("a\0b").unicodeScalars.contains("\0"))
    }

    /// A quote followed by a combining mark is one `Character`, different from the quote.
    @Test func combiningMarksDoNotHideQuotes() throws {
        #expect(postgres.quotedIdentifier("a\"\u{301}b").unicodeScalars.filter { $0 == "\"" }.count == 4)
        #expect(mysql.quotedIdentifier("a`\u{301}b").unicodeScalars.filter { $0 == "`" }.count == 4)
        #expect(try postgres.textLiteral("a'\u{301}b").unicodeScalars.filter { $0 == "'" }.count == 4)
        #expect(try mysql.textLiteral("a\\\u{301}'\u{301}b").unicodeScalars.filter { $0 == "'" }.count == 4)
    }

    @Test func textLiterals() throws {
        #expect(try postgres.textLiteral("it's") == "'it''s'")
        #expect(try postgres.textLiteral(#"C:\new"#) == #"E'C:\\new'"#)
        #expect(try postgres.textLiteral(#"\'; DROP TABLE x; --"#) == #"E'\\''; DROP TABLE x; --'"#)
        #expect(try postgres.textLiteral("a\nb") == "'a\nb'")
        #expect(try mysql.textLiteral("it's") == "'it''s'")
        #expect(try mysql.textLiteral(#"\'; DROP TABLE x; --"#) == #"'\\''; DROP TABLE x; --'"#)
        #expect(try mysql.textLiteral("a\nb\r\0\u{1A}") == #"'a\nb\r\0\Z'"#)
        #expect(throws: DBError.self) { try postgres.textLiteral("a\0b") }
    }

    @Test func hostileTextNeverLeavesItsQuotes() throws {
        var generator = SplitMix(seed: 5)
        let pieces = ["'", "''", "\\", "\\'", "\"", "`", "\n", "\r", "\u{1A}", "\u{301}", ";", "--", "/*", "$$", "E'", "x", "é", "🛒", "%", "_"]
        for _ in 0..<5_000 {
            let text = (0..<Int.random(in: 0...12, using: &generator)).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
            let postgresLiteral = try postgres.textLiteral(text)
            #expect(LiteralReader.read(postgresLiteral, dialect: .postgres).map { Array($0.unicodeScalars) } == Array(text.unicodeScalars))
            let mysqlLiteral = try mysql.textLiteral(text)
            #expect(LiteralReader.read(mysqlLiteral, dialect: .mysql).map { Array($0.unicodeScalars) } == Array(text.unicodeScalars))
            // With NO_BACKSLASH_ESCAPES the text changes, but it is still a single string.
            #expect(LiteralReader.read(mysqlLiteral, dialect: .mysql, noBackslashEscapes: true) != nil)
        }
    }

    @Test func plainValues() throws {
        for dialect in [SQLDialect.postgres, .mysql] {
            #expect(try dialect.literal(.null, typeName: "jsonb", kind: .json) == "NULL")
            #expect(try dialect.literal(.int(-5), kind: .integer) == "-5")
            #expect(try dialect.literal(.uint(.max), kind: .integer) == "18446744073709551615")
            #expect(try dialect.literal(.decimal("12345678901234567890.123456789"), kind: .decimal) == "12345678901234567890.123456789")
            #expect(try dialect.literal(.double(1e-7), kind: .decimal) == "1e-07")
        }
        #expect(try postgres.literal(.bool(true), kind: .boolean) == "TRUE")
        #expect(try mysql.literal(.bool(true), kind: .boolean) == "1")
        #expect(try postgres.literal(.bool(false), typeName: "int4", kind: .integer) == "0")
    }

    @Test func numbersInTextColumnsAreQuoted() throws {
        #expect(try mysql.literal(.int(5), typeName: "varchar(10)", kind: .text) == "'5'")
        #expect(try mysql.literal(.int(1), typeName: "enum('1','2')", kind: .enumeration) == "'1'")
        #expect(try postgres.literal(.int(5), typeName: "text", kind: .text) == "'5'")
    }

    @Test func numbersFromAHostileServerAreText() throws {
        #expect(try postgres.literal(.decimal("1); DROP TABLE x; --"), kind: .decimal) == "'1); DROP TABLE x; --'")
        #expect(try mysql.literal(.decimal("1' OR '1'='1"), kind: .decimal) == "'1'' OR ''1''=''1'")
        #expect(try postgres.literal(.decimal("NaN"), typeName: "numeric", kind: .decimal) == "'NaN'")
        #expect(try mysql.literal(.decimal(""), kind: .decimal) == "''")
    }

    @Test func specialFloats() throws {
        #expect(try postgres.literal(.double(.nan)) == "'NaN'::float8")
        #expect(try postgres.literal(.double(-.infinity)) == "'-Infinity'::float8")
        #expect(throws: DBError.self) { try mysql.literal(.double(.infinity)) }
        // As numeric, 0.1 would never equal the float4 0.1.
        #expect(try postgres.literal(.double(0.1), typeName: "real", kind: .decimal) == "'0.1'::real")
    }

    @Test func bytes() throws {
        let data = Data([0x00, 0x27, 0x5C, 0xFF])
        #expect(try postgres.literal(.bytes(data), typeName: "bytea", kind: .binary) == #"E'\\x00275cff'::bytea"#)
        #expect(try mysql.literal(.bytes(data), typeName: "blob", kind: .binary) == "X'00275cff'")
        #expect(try mysql.literal(.bytes(Data())) == "X''")
    }

    @Test func casts() throws {
        #expect(try postgres.literal(.json(#"{"a":1}"#), typeName: "jsonb", kind: .json) == #"'{"a":1}'::jsonb"#)
        #expect(try postgres.literal(.temporal("2026-01-01 00:00:00+00"), typeName: "timestamp(3) with time zone", kind: .temporal)
            == "'2026-01-01 00:00:00+00'::timestamp with time zone")
        #expect(try postgres.literal(.text("6f9619ff-8b86-d011-b42d-00c04fc964ff"), typeName: "uuid", kind: .uuid) == "'6f9619ff-8b86-d011-b42d-00c04fc964ff'::uuid")
        #expect(try mysql.literal(.json("{}"), typeName: "json", kind: .json) == "'{}'")
        // A cast to these would cut the value in silence.
        #expect(try postgres.literal(.text("abcdef"), typeName: "varchar(3)", kind: .text) == "'abcdef'")
        #expect(try postgres.literal(.text("101"), typeName: "bit(3)", kind: .other) == "'101'")
        #expect(try mysql.literal(.text("101"), typeName: "bit(3)", kind: .other) == "b'101'")
        // Type names come from the server.
        #expect(try postgres.literal(.text("a"), typeName: "json; DROP TABLE x", kind: .json) == "'a'")
    }
}
