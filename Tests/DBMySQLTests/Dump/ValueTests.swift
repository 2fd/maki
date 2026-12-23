import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let binary: UInt16 = 63

/// A table with one column, and the literal that the copy has for each of its values.
private func literals(_ type: String, _ wire: FakeColumn, _ values: FakeValue..., version: String = "8.4.5") async throws -> [String] {
    let table = FakeShop.Table(name: "t", columns: [("x", type, "")], wire: [wire], rows: values.map { [$0] })
    let text = try await dump(FakeShop(tables: [table]), DumpRequest(format: .sql, content: .dataOnly), .init(version: version)).file.text
    let start = try #require(text.range(of: "VALUES\n(")), end = try #require(text.range(of: ");\n", range: start.upperBound..<text.endIndex))
    return text[start.upperBound..<end.lowerBound].components(separatedBy: "),\n(")
}

/// `enum_field_types` and the flags of the columns are the ones of the MySQL documentation, page `field_types_8h`.
@Suite(.timeLimit(.minutes(1))) struct ValueTests {
    @Test func numbers() async throws {
        #expect(try await literals("bigint unsigned", FakeColumn(name: "x", type: 8, characterSet: binary, flags: 32), "18446744073709551615", "0", nil) == ["18446744073709551615", "0", "NULL"])
        #expect(try await literals("int(6) unsigned zerofill", FakeColumn(name: "x", type: 3, characterSet: binary, flags: 96), "000042") == ["000042"])
        let digits = "-" + String(repeating: "9", count: 35) + "." + String(repeating: "8", count: 30)
        #expect(try await literals("decimal(65,30)", FakeColumn(name: "x", type: 246, characterSet: binary, decimals: 30), .text(digits)) == [digits])
        #expect(try await literals("year", FakeColumn(name: "x", type: 13, characterSet: binary, flags: 96), "0000", "2026") == ["0000", "2026"])
    }

    /// 0.1 as a FLOAT is 0.10000000149011612, and the server says `0.1`, which is another number for a DOUBLE.
    @Test(arguments: ["float", "float(7,4) unsigned", "double", "double(10,2)"]) func approximateNumbersHaveAllTheirDigits(type: String) async throws {
        let table = FakeShop.Table(name: "t", columns: [("x", type, "")], wire: [FakeColumn(name: "x", type: 5, characterSet: 63, decimals: 31)],
                                   rows: ["0.10000000149011612", "-1.7976931348623157e308", "3.4028234663852886e38", "-0", "5e-324"].map { [.text($0)] })
        let server = try await FakeShop(tables: [table]).start(), copy = try await dump(try await connect(server))
        #expect(server.statements.contains("SELECT `x` * 1e0 FROM `t`"))
        // As an integer, -0 loses its sign.
        #expect(try copy.file.text.contains("(0.10000000149011612),\n(-1.7976931348623157e308),\n(3.4028234663852886e38),\n(-0e0),\n(5e-324);\n"))
    }

    @Test func bytes() async throws {
        #expect(try await literals("varbinary(4)", FakeColumn(name: "x", characterSet: binary), .bytes([0, 0x27, 0xFF]), "", nil) == ["0x0027FF", "''", "NULL"])
        #expect(try await literals("blob", FakeColumn(name: "x", type: 252, characterSet: binary), .bytes([0x5C, 0x0A])) == ["0x5C0A"])
        #expect(try await literals("bit(10)", FakeColumn(name: "x", type: 16, length: 10, characterSet: binary, flags: 32), .bytes([2, 5])) == ["0x0205"])
        // Four bytes of SRID and the WKB of a point.
        let point: [UInt8] = [0xE6, 0x10, 0, 0, 1, 1, 0, 0, 0] + [UInt8](repeating: 0, count: 16)
        #expect(try await literals("point", FakeColumn(name: "x", type: 255, characterSet: binary), .bytes(point)) == ["0xE6100000" + "0101000000" + String(repeating: "00", count: 16)])
        #expect(try await literals("vector(1)", FakeColumn(name: "x", type: 242, characterSet: binary), .bytes([0, 0, 0x80, 0x3F])) == ["0x0000803F"])
    }

    @Test func text() async throws {
        let odd = "it's \"x\"\\ `y`\n\r\t\u{0}\u{1A}; ñ 🦆 \u{202E}"
        #expect(try await literals("text", FakeColumn(name: "x", type: 252), .text(odd), "", "NULL") == [#"'it\'s "x"\\ `y`\n\r"# + "\t" + #"\0\Z; ñ 🦆 "# + "\u{202E}'", "''", "'NULL'"])
        #expect(try await literals("enum('a','b')", FakeColumn(name: "x", type: 254, flags: 256), "b") == ["'b'"])
        #expect(try await literals("set('a','b')", FakeColumn(name: "x", type: 254, flags: 2048), "a,b") == ["'a,b'"])
        #expect(try await literals("json", FakeColumn(name: "x", type: 245, characterSet: binary), #"{"a": "\n", "b": 1.0}"#) == [#"'{"a": "\\n", "b": 1.0}'"#])
    }

    @Test func momentsOfTime() async throws {
        #expect(try await literals("datetime(6)", FakeColumn(name: "x", type: 12, characterSet: binary, decimals: 6), "0000-00-00 00:00:00.000000", "2026-02-28 01:02:03.000004")
            == ["'0000-00-00 00:00:00.000000'", "'2026-02-28 01:02:03.000004'"])
        #expect(try await literals("date", FakeColumn(name: "x", type: 10, characterSet: binary), "0000-00-00", "2026-00-00") == ["'0000-00-00'", "'2026-00-00'"])
        #expect(try await literals("time", FakeColumn(name: "x", type: 11, characterSet: binary), "-838:59:59") == ["'-838:59:59'"])
        #expect(try await literals("timestamp", FakeColumn(name: "x", type: 7, characterSet: binary), "2026-10-25 01:30:00") == ["'2026-10-25 01:30:00'"])
    }

    /// MariaDB says that these are binary, and reads bytes as the 16 of the value and not as its text.
    @Test(arguments: [("uuid", "123e4567-e89b-12d3-a456-426655440000"), ("inet6", "2001:db8::ff00:42:8329"), ("inet4", "10.0.0.1")])
    func typesOfMariaDB(type: String, value: String) async throws {
        #expect(try await literals(type, FakeColumn(name: "x", type: 254, characterSet: binary), .text(value), version: "11.4.2-MariaDB") == ["'\(value)'"])
    }

    /// A server that lies about a number cannot write code in the file.
    @Test(arguments: ["1);DROP TABLE t;--", "1 ", "", "0x41", "-", "1e", "1.2.3", ".", "NaN", "\\! ls"]) func numbersThatAreNot(value: String) async throws {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
        #expect(try await literals("int", FakeShop.integer, .text(value)) == ["'\(escaped)'"])
    }

    @Test(arguments: [".5", "-1.5E+7", "1e-7", "12.", "+1"]) func otherWaysToWriteANumber(value: String) async throws {
        #expect(try await literals("double", FakeColumn(name: "x", type: 5, characterSet: binary), .text(value)) == [value.hasPrefix("+") ? "'+1'" : value])
    }

    // MARK: Statements

    @Test func namesInQuotes() async throws {
        let table = FakeShop.Table(name: "a`b; c", columns: [("odd`name", "int", ""), ("select", "int", "INVISIBLE")], wire: [FakeShop.integer, FakeShop.integer], rows: [["1", "2"]],
                                   definition: "CREATE TABLE `a``b; c` (\n  `odd``name` int,\n  `select` int /*!80023 INVISIBLE */\n)")
        let copy = try await dump(FakeShop(tables: [table]))
        #expect(copy.report.warnings.isEmpty)
        #expect(try copy.file.text.contains("INSERT INTO `a``b; c` (`odd``name`, `select`) VALUES\n(1,2);\n"))
    }

    @Test func rowsWithoutColumnsToWrite() async throws {
        let table = FakeShop.Table(name: "t", columns: [("x", "int", "STORED GENERATED")], wire: [FakeColumn(name: "NULL", type: 6)], rows: [[nil], [nil]], definition: "CREATE TABLE `t` (`x` int AS (1) STORED)")
        let server = try await FakeShop(tables: [table]).start(), copy = try await dump(try await connect(server))
        #expect(server.statements.contains("SELECT NULL FROM `t`"))
        #expect(try copy.file.text.contains("INSERT INTO `t` () VALUES\n(),\n();\n"))
        #expect(copy.report.items == 2)
    }

    @Test func emptyTable() async throws {
        let copy = try await dump(FakeShop(tables: [.init(name: "t")]))
        #expect(try !copy.file.text.contains("INSERT"))
        #expect(copy.report.objects == 1 && copy.report.items == 0)
    }

    /// Each statement fits in the smallest `max_allowed_packet` that servers usually have, and a row that does not goes alone.
    /// Any byte can take two, so a row of more than half the limit is alone too.
    @Test func sizeOfStatements() async throws {
        let sizes = [1, 700_000, 400_000, 10, 1_500_000, 10, 10], quotes = String(repeating: "'", count: 600_000)
        let table = FakeShop.Table(name: "t", columns: [("x", "longtext", "")], wire: [FakeColumn(name: "x", type: 252)],
                                   rows: sizes.map { [.text(String(repeating: "x", count: $0))] } + [[.text(quotes)]])
        let copy = try await dump(FakeShop(tables: [table]))
        let inserts = try copy.file.statements.filter { $0.starts(with: Data("INSERT".utf8)) }
        #expect(inserts.map(\.count).map { $0 <= InsertWriter.statementLimit } == [true, true, true, false, true, false])
        #expect(inserts.map { String(decoding: $0, as: UTF8.self).components(separatedBy: ",\n").count } == [1, 1, 2, 1, 2, 1])
        #expect(copy.report.warnings.isEmpty)
        #expect(copy.report.items == 8)
    }

    @Test func aRowThatNeedsAServerWithLargerMessages() async throws {
        let table = FakeShop.Table(name: "t", columns: [("x", "longblob", "")], wire: [FakeColumn(name: "x", type: 252, characterSet: binary)], rows: [[.bytes([UInt8](repeating: 0xAB, count: 9 << 20))]])
        let copy = try await dump(FakeShop(tables: [table]))
        #expect(copy.report.warnings == ["The copy has a row that takes 18 MB as SQL. The server that restores it, and mysql if you use it, need a max_allowed_packet of at least 19 MB."])
    }

    @Test func aRowThatIsTooLarge() async throws {
        let table = FakeShop.Table(name: "t", columns: [("x", "longblob", "")], wire: [FakeColumn(name: "x", type: 252, characterSet: binary)], rows: [[.bytes([UInt8](repeating: 1, count: 3 << 20))]])
        let server = try await FakeShop(tables: [table]).start()
        var tuning = MySQLSession.Tuning.fast
        tuning.dumpedRow = 2 << 20
        let session = try await connect(server, tuning: tuning)
        #expect(await failure { try await dump(session) }?.localizedDescription == "A row of “t” takes 3 MB, and the limit is 2 MB. Copy the other tables without it.")
        try await session.ping()
    }

    /// Reads the literals back with another code than the one that wrote them.
    @Test func anyBytesComeBack() async throws {
        var random = SystemRandomNumberGenerator()
        let special: [UInt8] = [0, 0x0A, 0x0D, 0x1A, 0x22, 0x27, 0x5C, 0x60, 0x2C, 0x28, 0x29, 0x3B]
        let rows = (0..<400).map { _ in
            (0..<2).map { _ in (0..<Int.random(in: 0...200, using: &random)).map { _ in Bool.random(using: &random) ? special.randomElement(using: &random)! : UInt8.random(in: 0...127, using: &random) } }
        }
        let table = FakeShop.Table(name: "t", columns: [("a", "text", ""), ("b", "blob", "")], wire: [FakeColumn(name: "a", type: 252), FakeColumn(name: "b", type: 252, characterSet: binary)],
                                   rows: rows.map { $0.map(FakeValue.bytes) })
        let copy = try await dump(FakeShop(tables: [table]))
        let insert = try #require(try copy.file.statements.first { $0.starts(with: Data("INSERT".utf8)) })
        let start = try #require(insert.range(of: Data("VALUES\n".utf8))).upperBound
        var reader = LiteralReader(Array(insert[start...]))
        #expect(reader.rows() == rows)
    }
}

/// Reads `(literal,literal),(…)` as the section “String Literals” of the MySQL reference manual says.
private struct LiteralReader {
    private var rest: ArraySlice<UInt8>
    init(_ bytes: [UInt8]) { rest = bytes[...] }

    mutating func rows() -> [[[UInt8]]] {
        var rows: [[[UInt8]]] = []
        while let next = rest.popFirst() {
            if next == UInt8(ascii: "(") { rows.append([value()]) } else if next == UInt8(ascii: ","), rest.first != UInt8(ascii: "\n") { rows[rows.count - 1].append(value()) }
        }
        return rows
    }

    private mutating func value() -> [UInt8] {
        var bytes: [UInt8] = []
        guard rest.popFirst() == UInt8(ascii: "'") else {
            rest = rest.dropFirst() // the x of 0x
            while let high = rest.first.flatMap({ Character(Unicode.Scalar($0)).hexDigitValue }), let low = Character(Unicode.Scalar(rest[rest.startIndex + 1])).hexDigitValue {
                bytes.append(UInt8(high << 4 | low))
                rest = rest.dropFirst(2)
            }
            return bytes
        }
        while let byte = rest.popFirst(), byte != UInt8(ascii: "'") {
            guard byte == UInt8(ascii: "\\"), let letter = rest.popFirst() else { bytes.append(byte); continue }
            let plain: UInt8 = switch letter {
            case UInt8(ascii: "0"): 0
            case UInt8(ascii: "n"): 0x0A
            case UInt8(ascii: "r"): 0x0D
            case UInt8(ascii: "Z"): 0x1A
            default: letter
            }
            bytes.append(plain)
        }
        return bytes
    }
}
