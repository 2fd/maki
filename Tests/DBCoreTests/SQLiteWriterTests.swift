import DBCore
import Foundation
import SQLite3
import Testing

/// The SQLite of macOS, which runs what this app writes.
private final class RealSQLite {
    private var database: OpaquePointer?
    init(_ schema: String = "") {
        sqlite3_open_v2(":memory:", &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_MEMORY | SQLITE_OPEN_NOMUTEX, nil)
        precondition(sqlite3_exec(database, schema, nil, nil, nil) == SQLITE_OK)
    }
    deinit { sqlite3_close_v2(database) }

    struct Failure: Error { let message: String }

    /// Each value as `class:text`, with the class that SQLite gave it, and bytes in hexadecimal.
    @discardableResult
    func rows(_ text: String) throws -> [[String]] {
        var statement: OpaquePointer?, tail: UnsafePointer<CChar>?
        guard sqlite3_prepare_v2(database, text, -1, &statement, &tail) == SQLITE_OK else { throw Failure(message: String(cString: sqlite3_errmsg(database)) + " in " + text) }
        defer { sqlite3_finalize(statement) }
        guard let tail, tail.pointee == 0 else { throw Failure(message: "several statements in \(text)") }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    let bytes = { sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) } ?? Data() }
                    return switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: "integer:\(sqlite3_column_int64(statement, column))"
                    case SQLITE_FLOAT: "real:\(sqlite3_column_double(statement, column))"
                    case SQLITE_TEXT: "text:" + String(decoding: bytes(), as: UTF8.self)
                    case SQLITE_BLOB: "blob:" + bytes().map { String(format: "%02x", $0) }.joined()
                    default: "null"
                    }
                })
            case SQLITE_DONE: return rows
            default: throw Failure(message: String(cString: sqlite3_errmsg(database)) + " in " + text)
            }
        }
    }

    func names(_ text: String) -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, text, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        return (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
    }
    var changes: Int { Int(sqlite3_changes(database)) }
}

@Suite struct SQLiteWriterTests {
    private let dialect = SQLDialect.sqlite, builder = SQLBuilder(dialect: .sqlite)

    @Test(arguments: [
        (.null, "null"), (.int(.min), "integer:-9223372036854775808"), (.int(.max), "integer:9223372036854775807"), (.uint(5), "integer:5"), (.bool(true), "integer:1"), (.bool(false), "integer:0"),
        (.double(5), "real:5.0"), (.double(0.1), "real:0.1"), (.double(-1e-300), "real:-1e-300"), (.double(1e21), "real:1e+21"), (.double(.infinity), "real:inf"), (.double(-.infinity), "real:-inf"), (.double(.pi), "real:\(Double.pi)"),
        (.decimal("12.50"), "real:12.5"), (.decimal("7"), "integer:7"), (.decimal("7); DROP"), "text:7); DROP"), (.text("5"), "text:5"), (.text("it's \\ \"x\" \n\r;--"), "text:it's \\ \"x\" \n\r;--"), (.text("a\0'b\0"), "text:a\0'b\0"), (.text("\0"), "text:\0"), (.text(""), "text:"),
        (.text("'\u{301}"), "text:'\u{301}"), (.temporal("2026-01-01"), "text:2026-01-01"), (.json(#"{"a":"b"}"#), #"text:{"a":"b"}"#), (.bytes(Data([0, 39, 255])), "blob:0027ff"), (.bytes(Data()), "blob:"),
    ] as [(DBValue, String)])
    func aLiteralKeepsItsClass(_ value: DBValue, _ expected: String) throws {
        #expect(try RealSQLite().rows("SELECT \(dialect.literal(value))") == [[expected]])
        // In a column without a type, and next to others.
        let database = RealSQLite("CREATE TABLE t (a, b)")
        try database.rows("INSERT INTO t VALUES (\(dialect.literal(value)), \(dialect.literal(value)))")
        #expect(try database.rows("SELECT a, b FROM t") == [[expected, expected]])
    }

    @Test func whatSQLiteCannotStoreIsAnError() {
        for value in [DBValue.double(.nan), .uint(UInt64(Int64.max) + 1), .uint(.max)] {
            #expect { try dialect.literal(value) } throws: { if case DBError.unsupported = $0 { true } else { false } }
        }
    }

    @Test func namesAreQuoted() throws {
        let names = ["a\"b", "select", "x; DROP TABLE t", "[a]", "`", "'", "ñ", "a b", "\\"], database = RealSQLite()
        for name in names {
            try database.rows("CREATE TABLE \(dialect.quotedName(of: ObjectRef(name: name))) (\(dialect.quotedIdentifier(name)))")
            #expect(database.names(try builder.browse(BrowseRequest(object: ObjectRef(name: name)))) == [name])
        }
        #expect(try database.rows("SELECT count(*) FROM sqlite_schema") == [["integer:\(names.count)"]])
    }

    // MARK: Browsing and changes

    @Test func browsesWithTheNumberOfTheRow() throws {
        let database = RealSQLite("CREATE TABLE t (a, b); INSERT INTO t VALUES (1, 'x'), (1, 'x'); CREATE TABLE u (id INTEGER PRIMARY KEY, a); INSERT INTO u VALUES (7, 'z')")
        let table = ObjectRef(name: "t"), row = ColumnInfo(name: SQLiteRowID.names[0], typeName: "INTEGER", kind: .integer, isNullable: false, isPrimaryKey: true, isGenerated: true)
        let columns = [row, ColumnInfo(name: "a", typeName: "", kind: .other), ColumnInfo(name: "b", typeName: "", kind: .other)]
        let text = try builder.browse(BrowseRequest(object: table, sort: [SortOrder(column: "a", ascending: false)], limit: 10), columns: columns)
        #expect(text == #"SELECT "rowid" AS "rowid", "a" AS "a", "b" AS "b" FROM "t" ORDER BY "a" DESC, "rowid" ASC LIMIT 10"#)
        #expect(database.names(text) == ["rowid", "a", "b"])
        #expect(try database.rows(text) == [["integer:1", "integer:1", "text:x"], ["integer:2", "integer:1", "text:x"]])
        // Two equal rows, and only one of them changes.
        for change in [RowChange.update(identity: ["rowid": .int(2)], values: ["b": .text("y")]), .delete(identity: ["rowid": .int(1)])] {
            try database.rows(try #require(builder.statements(for: ChangeSet(object: table, columns: columns, changes: [change])).first))
            #expect(database.changes == 1)
        }
        #expect(try database.rows("SELECT rowid, b FROM t") == [["integer:2", "text:y"]])
        // SQLite answers with the name of the key for the other names of the row.
        #expect(database.names(try builder.browse(BrowseRequest(object: ObjectRef(name: "u")), columns: [ColumnInfo(name: "_rowid_", typeName: "INTEGER", kind: .integer)])) == ["_rowid_"])
        #expect(try builder.browse(BrowseRequest(object: table, offset: 5), columns: [columns[1]]) == #"SELECT * FROM "t" LIMIT 300 OFFSET 5"#)
    }

    @Test func changesRowsByAnyKey() throws {
        let database = RealSQLite("CREATE TABLE t (id INTEGER, part ANY, name TEXT, size REAL, PRIMARY KEY (id, part)) STRICT, WITHOUT ROWID")
        let columns = [ColumnInfo(name: "id", typeName: "INTEGER", kind: .integer, isNullable: false, isPrimaryKey: true), ColumnInfo(name: "part", typeName: "ANY", kind: .other, isNullable: false, isPrimaryKey: true),
                       ColumnInfo(name: "name", typeName: "TEXT", kind: .text), ColumnInfo(name: "size", typeName: "REAL", kind: .decimal)]
        func apply(_ changes: RowChange...) throws {
            for text in try builder.statements(for: ChangeSet(object: ObjectRef(name: "t"), columns: columns, changes: changes)) {
                try database.rows(text)
                #expect(database.changes == 1, "\(text)")
            }
        }
        // The number 5 and the text `5` are two keys, and 2^63 - 1 keeps its digits.
        try apply(.insert(values: ["id": .int(.max), "part": .int(5), "name": .text("a"), "size": .decimal("1")]), .insert(values: ["id": .int(.max), "part": .text("5"), "name": .null]), .insert(values: ["id": .int(1), "part": .bytes(Data([1]))]))
        try apply(.update(identity: ["id": .int(.max), "part": .text("5")], values: ["name": .text("it's")]), .delete(identity: ["id": .int(1), "part": .bytes(Data([1]))]))
        #expect(try database.rows("SELECT * FROM t ORDER BY part") == [["integer:\(Int64.max)", "integer:5", "text:a", "real:1.0"], ["integer:\(Int64.max)", "text:5", "text:it's", "null"]])
        #expect(throws: DBError.self) { try builder.statements(for: ChangeSet(object: ObjectRef(name: "t"), columns: columns, changes: [.delete(identity: ["id": .null])])) }
        #expect(throws: DBError.self) { try builder.statements(for: ChangeSet(object: ObjectRef(name: "t"), columns: columns, changes: [.delete(identity: [:])])) }
        #expect(try builder.statements(for: ChangeSet(object: ObjectRef(schema: "main", name: "t"), columns: [], changes: [.insert(values: [:])])) == [#"INSERT INTO "main"."t" DEFAULT VALUES"#])
    }

    // MARK: Filters

    private func matches(_ database: RealSQLite, _ column: ColumnInfo, _ op: FilterOperator, _ value: String) throws -> [String] {
        let text = try builder.browse(BrowseRequest(object: ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: column.name, op: op, value: value)], matchAll: true)), columns: [column])
        #expect(try database.rows(builder.count(ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: column.name, op: op, value: value)], matchAll: true), columns: [column])) == [["integer:\(database.rows(text).count)"]])
        return try database.rows(text).map { $0[0] }
    }

    @Test func filtersAColumnWithoutAType() throws {
        let database = RealSQLite("CREATE TABLE t (a); INSERT INTO t VALUES (5), ('5'), (5.5), ('abc'), (NULL), (x'35')"), column = ColumnInfo(name: "a", typeName: "", kind: .other)
        #expect(try matches(database, column, .equals, "5") == ["integer:5", "text:5"])
        #expect(try matches(database, column, .equals, "abc") == ["text:abc"])
        #expect(try matches(database, column, .lessThan, " 5.5 ") == ["integer:5", "text:5"])
        #expect(try matches(database, column, .inList, "5, abc") == ["integer:5", "text:abc"])
        #expect(try matches(database, column, .isNull, "") == ["null"])
        // Every filter value is a text when the columns are not known yet.
        #expect(try builder.count(ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: "a", value: "5")], matchAll: true)) == #"SELECT COUNT(*) FROM "t" WHERE "a" = '5'"#)
    }

    @Test func filtersByText() throws {
        let long = String(repeating: "ab%_!'", count: 12)
        let database = RealSQLite("CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('Hello world'), ('50% off'), ('500 off'), ('a_b'), (NULL)"), column = ColumnInfo(name: "a", typeName: "TEXT", kind: .text)
        try database.rows("INSERT INTO t VALUES (\(dialect.textLiteral("x \(long.uppercased()) y")))")
        #expect(try matches(database, column, .contains, "HELLO") == ["text:Hello world"] && matches(database, column, .contains, "0%") == ["text:50% off"] && matches(database, column, .contains, "_") .count == 2)
        #expect(try matches(database, column, .startsWith, "50") == ["text:50% off", "text:500 off"] && matches(database, column, .endsWith, "OFF").count == 2 && matches(database, column, .notContains, "o").count == 2)
        // D1 takes no pattern longer than 50 bytes.
        for (op, value, count) in [(FilterOperator.contains, long, 1), (.startsWith, "X \(long)", 1), (.endsWith, "\(long) Y", 1), (.startsWith, long, 0), (.notContains, long, 4)] {
            let text = try builder.browse(BrowseRequest(object: ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: "a", op: op, value: value)], matchAll: true)), columns: [column])
            #expect(!text.contains("LIKE"))
            #expect(try matches(database, column, op, value).count == count, "\(op)")
        }
        let exact = String(repeating: "x", count: 48)
        #expect(try builder.count(ObjectRef(name: "t"), filter: .conditions([FilterCondition(column: "a", op: .contains, value: exact)], matchAll: true)).contains("LIKE '%\(exact)%'"))
    }

    @Test func filtersOtherTypes() throws {
        let database = RealSQLite("CREATE TABLE t (a INTEGER, b REAL, c BOOLEAN, d DATETIME, e BLOB, f JSON); INSERT INTO t VALUES (9223372036854775807, 0.1, 1, '2026-01-01', x'00ff', '{\"a\":1}'), (1, 2, 0, 1700000000, x'01', '[]')")
        func count(_ name: String, _ type: String, _ kind: ValueKind, _ op: FilterOperator, _ value: String) throws -> Int { try matches(database, ColumnInfo(name: name, typeName: type, kind: kind), op, value).count }
        #expect(try count("a", "INTEGER", .integer, .equals, "9223372036854775807") == 1 && count("a", "INTEGER", .integer, .greaterThan, "9223372036854775806") == 1)
        #expect(try count("b", "REAL", .decimal, .equals, "0.1") == 1 && count("c", "BOOLEAN", .boolean, .equals, "true") == 1 && count("d", "DATETIME", .temporal, .equals, "2026-01-01") == 1 && count("d", "DATETIME", .temporal, .equals, "1700000000") == 1)
        #expect(try count("e", "BLOB", .binary, .equals, "0x00ff") == 1 && count("f", "JSON", .json, .equals, #"{"a":1}"#) == 1)
        #expect(throws: DBError.self) { try count("a", "INTEGER", .integer, .equals, "1 OR 1") }
    }

    @Test func aWrittenFilterStaysInsideItsBrackets() throws {
        let database = RealSQLite("CREATE TABLE t (a, \"b)\"); INSERT INTO t VALUES (1, 2)")
        func filter(_ text: String) throws -> String { try builder.browse(BrowseRequest(object: ObjectRef(name: "t"), filter: .raw(text))) }
        for text in ["a = 1", "WHERE a = 1 AND ([b)] = 2)", "`b)` = 2", "a = 1 OR 'x)' = ')'", "json_extract('{\"a\":1}', '$.a') = 1", "a IN (SELECT 1)", "'a' || a$b IS NULL OR a = 1"] where !text.contains("$b") { #expect(try database.rows(filter(text)).count == 1, "\(text)") }
        for text in ["a = 1) OR (1 = 1", "[a = 1", "a = 1; DROP TABLE t", "a = 1 --", "a = 1 /* x", "a = :a(')", "a = ?", "a = $x", "a = @x", "a = #x", "x = '", "a = \"b", "[a]) OR ([b)] = 2"] {
            #expect(throws: DBError.self, "\(text)") { try filter(text) }
        }
    }

    // MARK: Values

    private func parse(_ text: String, _ type: String, _ kind: ValueKind) throws -> DBValue { try ValueParser.parse(text, for: ColumnInfo(name: "a", typeName: type, kind: kind), dialect: .sqlite) }

    @Test func readsWhatTheUserTypes() throws {
        #expect(try parse(" 9223372036854775807 ", "INT", .integer) == .int(.max) && parse("-5", "TINYINT", .integer) == .int(-5) && parse("300", "TINYINT", .integer) == .int(300))
        #expect(try parse("0.1", "REAL", .decimal) == .decimal("0.1") && parse("1e3", "NUMERIC", .decimal) == .decimal("1e3") && parse("123456789012345678", "DECIMAL", .decimal) == .decimal("123456789012345678") && parse("-Infinity", "REAL", .decimal) == .double(-.infinity))
        #expect(try parse("3.141592653589793", "REAL", .decimal) == .decimal("3.141592653589793") && parse("1.10", "REAL", .decimal) == .decimal("1.10") && parse("0", "REAL", .decimal) == .decimal("0") && parse("0.000", "REAL", .decimal) == .decimal("0.000"))
        // SQLite does not look at the length.
        #expect(try parse(" abc ", "VARCHAR(2)", .text) == .text(" abc ") && parse("", "TEXT", .text) == .text("") && parse("A-b", "UUID", .uuid) == .text("A-b"))
        #expect(try parse("yes", "BOOLEAN", .boolean) == .bool(true) && parse("0x00ff", "BLOB", .binary) == .bytes(Data([0, 255])) && parse("[1]", "JSON", .json) == .json("[1]"))
        #expect(try parse("2026-02-28", "DATE", .temporal) == .temporal("2026-02-28") && parse("1700000000", "DATETIME", .temporal) == .temporal("1700000000"))
        #expect(try parse("5", "", .other) == .int(5) && parse("1.5", "ANY", .other) == .double(1.5) && parse("007", "", .other) == .text("007") && parse("1.50", "", .other) == .text("1.50") && parse("abc", "", .other) == .text("abc") && parse("0xff", "", .other) == .bytes(Data([255])))
        // `STRING` turns numbers into numbers by itself.
        #expect(try parse("5", "STRING", .other) == .text("5"))
    }

    @Test(arguments: [
        ("abc", "INTEGER", .integer), ("1.5", "INTEGER", .integer), ("9223372036854775808", "INTEGER", .integer), ("", "INTEGER", .integer), ("abc", "REAL", .decimal), ("0.12345678901234567890", "NUMERIC", .decimal), ("92233720368547758080001", "NUMERIC", .decimal),
        ("1e400", "REAL", .decimal), ("1e99999999999999999999", "REAL", .decimal), ("maybe", "BOOLEAN", .boolean), ("xyz", "BLOB", .binary), ("{", "JSON", .json), ("2026-02-30", "DATE", .temporal), ("soon", "DATE", .temporal), (" ", "DATE", .temporal),
    ] as [(String, String, ValueKind)])
    func catchesWhatSQLiteWouldTakeInSilence(_ text: String, _ type: String, _ kind: ValueKind) {
        #expect { try parse(text, type, kind) } throws: { if case DBError.syntax = $0 { true } else { false } }
    }

    /// What the parser accepts is what the column shows afterwards.
    @Test func aNumberThatIsAcceptedIsNotRounded() throws {
        let database = RealSQLite("CREATE TABLE t (a NUMERIC, b REAL)")
        for text in ["0.1", "123456789012345678", "-9223372036854775808", "1.7976931348623157e308", "5e-324", "999999999999999", "0.30000000000000004", "1e3"] {
            let literal = try dialect.literal(parse(text, "NUMERIC", .decimal), typeName: "NUMERIC", kind: .decimal)
            try database.rows("DELETE FROM t")
            try database.rows("INSERT INTO t (a) VALUES (\(literal))")
            let shown = try #require(database.rows("SELECT a FROM t")[0][0].split(separator: ":").last.map(String.init))
            #expect(Decimal(string: shown) == Decimal(string: text), "\(text): \(shown)")
        }
    }
}
