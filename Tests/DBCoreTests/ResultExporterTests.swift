import DBCore
import Foundation
import Testing

@Suite("Exporters")
struct ResultExporterTests {
    private let result = ResultSet(
        columns: [ResultColumn(name: "id", typeName: "int8", kind: .integer), ResultColumn(name: "name", typeName: "text", kind: .text),
                  ResultColumn(name: "meta", typeName: "jsonb", kind: .json)],
        rows: [[.int(1), .text("Ana"), .json("{\"a\": 1}")], [.int(20), .null, .null], [.int(3), .text(""), .json("[]")]])

    private func one(_ value: DBValue, _ kind: ValueKind = .text, name: String = "c", format: ExportFormat, options: ExportOptions = ExportOptions()) throws -> String {
        try ResultExporter.string(from: ResultSet(columns: [ResultColumn(name: name, kind: kind)], rows: [[value]]), format: format, options: options)
    }

    // MARK: CSV and TSV

    @Test func csv() throws {
        #expect(try ResultExporter.string(from: result, format: .csv) == "id,name,meta\r\n1,Ana,\"{\"\"a\"\": 1}\"\r\n20,,\r\n3,\"\",[]\r\n")
        #expect(try ResultExporter.string(from: result, format: .csv, options: ExportOptions(includesHeader: false)).hasPrefix("1,Ana"))
    }

    @Test(arguments: [("a,b", "\"a,b\""), ("a\"b", "\"a\"\"b\""), ("a\nb", "\"a\nb\""), ("a\r\nb", "\"a\r\nb\""), (" a ", " a "), ("a\tb", "a\tb"), ("=1+1", "=1+1"),
                      ("\"\u{301}x", "\"\"\"\u{301}x\"")])
    func csvQuoting(_ text: String, _ cell: String) throws {
        #expect(try one(.text(text), format: .csv) == "c\r\n\(cell)\r\n")
    }

    @Test func tsv() throws {
        #expect(try ResultExporter.string(from: result, format: .tsv) == "id\tname\tmeta\n1\tAna\t\"{\"\"a\"\": 1}\"\n20\t\t\n3\t\t[]\n")
        #expect(try one(.text("a\tb"), format: .tsv) == "c\n\"a\tb\"\n")
        #expect(try one(.text("a,b"), format: .tsv) == "c\na,b\n")
    }

    @Test(arguments: [ExportFormat.csv, .tsv])
    func formulaProtection(_ format: ExportFormat) throws {
        let options = ExportOptions(includesHeader: false, protectsFormulas: true)
        func cell(_ value: DBValue) throws -> String { try one(value, format: format, options: options).trimmingCharacters(in: .newlines) }
        for text in ["=1+1", "+cmd|' /C calc'!A0", "-2+3", "@SUM(A1)", "＝1+1"] { #expect(try cell(.text(text)) == "'" + text) }
        #expect(try cell(.text("=HYPERLINK(\"x\")")) == "\"'=HYPERLINK(\"\"x\"\")\"")
        #expect(try cell(.text("-12.5")) == "-12.5")
        #expect(try cell(.int(-5)) == "-5")
        #expect(try cell(.text("a=b")) == "a=b")
        #expect(try cell(.decimal("=1+1")) == "'=1+1", "a server can put anything in a number")
        let header = try one(.text("x"), name: "=1+1", format: format, options: ExportOptions(protectsFormulas: true))
        #expect(header.hasPrefix("'=1+1"))
    }

    // MARK: JSON

    @Test func json() throws {
        #expect(try ResultExporter.string(from: result, format: .json) == """
        [
          {"id": 1, "name": "Ana", "meta": {"a":1}},
          {"id": 20, "name": null, "meta": null},
          {"id": 3, "name": "", "meta": []}
        ]

        """)
        #expect(try ResultExporter.string(from: ResultSet(columns: result.columns), format: .json) == "[]\n")
        #expect(try ResultExporter.string(from: ResultSet(commandTag: "OK"), format: .json) == "[]\n")
    }

    @Test func jsonLines() throws {
        let text = try ResultExporter.string(from: result, format: .jsonLines)
        #expect(text == "{\"id\": 1, \"name\": \"Ana\", \"meta\": {\"a\":1}}\n{\"id\": 20, \"name\": null, \"meta\": null}\n{\"id\": 3, \"name\": \"\", \"meta\": []}\n")
        // A pretty-printed value must not break the line.
        #expect(try one(.json("{\n  \"a\": \"x\\n y\"\n}"), .json, format: .jsonLines) == "{\"c\": {\"a\":\"x\\n y\"}}\n")
    }

    @Test(arguments: [
        (DBValue.uint(.max), "18446744073709551615"), (.int(.min), "-9223372036854775808"), (.decimal("0.1234567890123456789012345"), "0.1234567890123456789012345"),
        (.decimal("1.50"), "1.50"), (.double(0.1), "0.1"), (.double(1e300), "1e+300"), (.double(.nan), "\"nan\""), (.decimal("NaN"), "\"NaN\""), (.decimal("007"), "\"007\""),
        (.decimal("+1"), "\"+1\""), (.bool(true), "true"), (.null, "null"), (.bytes(Data([1, 255])), "\"0x01ff\""), (.temporal("2026-01-01"), "\"2026-01-01\""),
        (.text("a\"\\\n\u{1B}[31m\u{9B}é🛒"), #""a\"\\\n\u001b[31m\u009bé🛒""#), (.json("12345678901234567890.10"), "12345678901234567890.10"),
        (.json("{\"b\": 1, \"a\": 1, \"a\": 2}"), "{\"b\":1,\"a\":1,\"a\":2}"), (.json("{broken"), "\"{broken\""), (.json(""), "\"\""),
    ])
    func jsonValues(_ value: DBValue, _ expected: String) throws {
        #expect(try one(value, format: .jsonLines) == "{\"c\": \(expected)}\n")
    }

    @Test func jsonIsAlwaysValid() throws {
        var generator = SplitMix(seed: 21)
        for _ in 0..<1_000 {
            let scalars = (0..<8).compactMap { _ in Unicode.Scalar(UInt32.random(in: 0...0x2FF, using: &generator)) }
            let text = String(String.UnicodeScalarView(scalars))
            let output = try one(.text(text), name: text, format: .jsonLines)
            let object = try JSONDecoder().decode([String: String].self, from: Data(output.utf8))
            #expect(object.first.map { Array($0.key.unicodeScalars) } == scalars)
            #expect(object.first.map { Array($0.value.unicodeScalars) } == scalars)
            let embedded = try one(.json(text), format: .json)
            #expect(throws: Never.self) { try JSONSerialization.jsonObject(with: Data(embedded.utf8)) }
        }
    }

    @Test func repeatedColumnNames() throws {
        let names = ["id", "id", "id_2", "id"].map { ResultColumn(name: $0) }
        let text = try ResultExporter.string(from: ResultSet(columns: names, rows: [[.int(1), .int(2), .int(3), .int(4)]]), format: .jsonLines)
        #expect(text == "{\"id\": 1, \"id_3\": 2, \"id_2\": 3, \"id_4\": 4}\n")
    }

    @Test func documentsReplaceRows() throws {
        let documents = ResultSet(columns: [ResultColumn(name: "_id")], rows: [[.text("1")], [.text("2")]], documents: ["{\"_id\": 1, \"deep\": {\"x\": [1]}}"])
        #expect(try ResultExporter.string(from: documents, format: .jsonLines) == "{\"_id\":1,\"deep\":{\"x\":[1]}}\n{\"_id\": \"2\"}\n")
        #expect(try ResultExporter.string(from: documents, format: .csv) == "_id\r\n1\r\n2\r\n")
    }

    // MARK: Other formats

    @Test func insert() throws {
        let format = ExportFormat.insert(.postgres, table: ObjectRef(schema: "public", name: "users"))
        #expect(try ResultExporter.string(from: result, format: format) == """
        INSERT INTO "public"."users" ("id", "name", "meta") VALUES (1, 'Ana', '{"a": 1}'::jsonb);
        INSERT INTO "public"."users" ("id", "name", "meta") VALUES (20, NULL, NULL);
        INSERT INTO "public"."users" ("id", "name", "meta") VALUES (3, '', '[]'::jsonb);

        """)
        #expect(try one(.text("a'\\"), format: .insert(.mysql, table: ObjectRef(name: "t"))) == #"INSERT INTO `t` (`c`) VALUES ('a''\\');"# + "\n")
        #expect(throws: DBError.self) { try one(.text("a\0"), format: .insert(.postgres, table: ObjectRef(name: "t"))) }
    }

    @Test func markdown() throws {
        #expect(try ResultExporter.string(from: result, format: .markdown)
            == "| id | name | meta |\n| ---: | --- | --- |\n| 1 | Ana | {\"a\": 1} |\n| 20 | NULL | NULL |\n| 3 |  | [] |\n")
        #expect(try one(.text("a|b\\|c\r\nd<b>"), format: .markdown).hasSuffix("| a\\|b\\\\\\|c<br>d\\<b> |\n"))
    }

    @Test func table() throws {
        #expect(try ResultExporter.string(from: result, format: .table) == """
        id | name | meta
        ---+------+---------
         1 | Ana  | {"a": 1}
        20 | NULL | NULL
         3 |      | []

        """)
        #expect(try ResultExporter.string(from: ResultSet(columns: result.columns), format: .table) == "id | name | meta\n---+------+-----\n")
        #expect(try ResultExporter.string(from: ResultSet(commandTag: "OK"), format: .table).isEmpty)
    }

    @Test func tableAlignsWideCharacters() throws {
        let columns = [ResultColumn(name: "a"), ResultColumn(name: "b")]
        let text = try ResultExporter.string(from: ResultSet(columns: columns, rows: [[.text("日本"), .int(1)], [.text("👩‍👩‍👧"), .int(2)], [.text("é"), .int(3)]]), format: .table)
        #expect(text == "a    | b\n-----+--\n日本 | 1\n👩‍👩‍👧   | 2\né    | 3\n")
    }

    @Test func tableIsSafeForTerminals() throws {
        let text = try one(.text("a\nb\t\u{1B}[2J\u{202E}\u{9B}x\r\u{7F}\0\u{2028}"), format: .table)
        #expect(text.split(separator: "\n").last == #"a\nb\t\u{1b}[2J\u{202e}\u{9b}x\r\u{7f}\u{0}\u{2028}"#)
    }

    @Test func oneHugeCellDoesNotPadEveryRow() throws {
        let columns = [ResultColumn(name: "a"), ResultColumn(name: "b")]
        let huge = String(repeating: "x", count: 100_000)
        let rows = [[DBValue.text(huge), .int(1)]] + Array(repeating: [DBValue.text("y"), .int(2)], count: 500)
        let text = try ResultExporter.string(from: ResultSet(columns: columns, rows: rows), format: .table)
        #expect(text.contains(huge))
        #expect(text.utf8.count < 200_000)
    }

    @Test(arguments: [ExportFormat.tsv, .csv, .json, .jsonLines, .insert(.mysql, table: ObjectRef(name: "t")), .markdown, .table])
    func rowsThatDoNotMatchTheColumns(_ format: ExportFormat) throws {
        let odd = ResultSet(columns: result.columns, rows: [[], [.int(1)], [.int(1), .int(2), .int(3), .int(4)]])
        #expect(try !ResultExporter.string(from: odd, format: format).isEmpty)
    }

    /// A sink that is not a `String`, as a file would be.
    @Test func streamsToAnySink() throws {
        struct Sink: TextOutputStream {
            var chunks: [String] = []
            mutating func write(_ text: String) { chunks.append(text) }
        }
        var sink = Sink()
        var exporter = ResultExporter(format: .csv, columns: result.columns)
        exporter.begin(to: &sink)
        for row in result.rows { try exporter.write(row, to: &sink) }
        exporter.finish(to: &sink)
        #expect(sink.chunks.count == 4)
        #expect(sink.chunks.joined() == (try ResultExporter.string(from: result, format: .csv)))
    }
}
