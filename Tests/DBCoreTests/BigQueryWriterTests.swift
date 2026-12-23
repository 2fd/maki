import DBCore
import Foundation
import Testing

/// The forms come from https://docs.cloud.google.com/bigquery/docs/reference/standard-sql/lexical, as there is no BigQuery to ask.
@Suite struct BigQueryWriterTests {
    private let dialect = SQLDialect.bigquery, builder = SQLBuilder(dialect: .bigquery)

    @Test func namesHaveTheEscapesOfAString() {
        #expect(dialect.quotedIdentifier("a`b\\c\"\n") == "`a\\`b\\\\c\"\\n`")
        #expect(dialect.quotedIdentifier("a\0b\r") == "`a\u{FFFD}b\\r`")
        #expect(dialect.quotedName(of: ObjectRef(schema: "my-project.sales", name: "orders")) == "`my-project.sales`.`orders`")
    }

    @Test func textHasNoWayOut() throws {
        #expect(try dialect.textLiteral("it's \\ \"x\"\n\r\0;") == #"'it\'s \\ "x"\n\r\x00;'"#)
        #expect(try dialect.textLiteral("\\'") == #"'\\\''"#)
        #expect(try dialect.textLiteral("'\u{301}") == "'\\'\u{301}'")
    }

    @Test(arguments: [
        (.null, "INT64", .integer, "NULL"), (.bool(true), "BOOL", .boolean, "TRUE"), (.bool(false), "STRING", .text, "'false'"), (.int(-5), "INT64", .integer, "-5"), (.decimal("1.5"), "FLOAT64", .decimal, "1.5"), (.double(.infinity), "FLOAT64", .decimal, "CAST('inf' AS FLOAT64)"),
        (.double(.nan), "FLOAT64", .decimal, "CAST('nan' AS FLOAT64)"), (.decimal("12345678901234567890.1"), "NUMERIC", .decimal, "NUMERIC '12345678901234567890.1'"), (.decimal("1.5"), "BIGNUMERIC(40, 2)", .decimal, "BIGNUMERIC '1.5'"), (.uint(.max), "INT64", .integer, "BIGNUMERIC '18446744073709551615'"),
        (.int(5), "STRING", .text, "'5'"), (.decimal("1) OR (1=1"), "NUMERIC", .decimal, "'1) OR (1=1'"), (.text("2026-01-01"), "DATE", .temporal, "DATE '2026-01-01'"), (.temporal("2026-01-01 00:00:00+00"), "TIMESTAMP", .temporal, "TIMESTAMP '2026-01-01 00:00:00+00'"),
        (.temporal("10:00:00"), "TIME", .temporal, "TIME '10:00:00'"), (.temporal("1-2 3 4:5:6"), "INTERVAL", .temporal, "CAST('1-2 3 4:5:6' AS INTERVAL)"), (.json(#"{"a":"\n"}"#), "JSON", .json, #"JSON '{"a":"\\n"}'"#), (.bytes(Data([0, 255])), "BYTES", .binary, "FROM_HEX('00ff')"),
        (.text("POINT(1 2)"), "GEOGRAPHY", .other, "ST_GEOGFROMTEXT('POINT(1 2)')"), (.text("a"), "STRING(10)", .text, "'a'"), (.text("a"), "json'); DROP", .other, "'a'"),
    ] as [(DBValue, String, ValueKind, String)])
    func writesLiterals(_ value: DBValue, _ type: String, _ kind: ValueKind, _ expected: String) throws {
        #expect(try dialect.literal(value, typeName: type, kind: kind) == expected)
    }

    @Test func whatHasNoLiteralIsAnError() {
        for type in ["ARRAY<INT64>", "STRUCT<a INT64>", "RANGE<DATE>"] { #expect(throws: DBError.self) { try dialect.literal(.text("x"), typeName: type, kind: .array) } }
        #expect(throws: DBError.self) { try builder.statements(for: ChangeSet(object: ObjectRef(schema: "d", name: "t"), columns: [], changes: [.insert(values: [:])])) }
    }

    @Test func filters() throws {
        func count(_ op: FilterOperator, _ value: String, _ type: String = "STRING", _ kind: ValueKind = .text) throws -> String {
            let text = try builder.count(ObjectRef(schema: "d", name: "t"), filter: .conditions([FilterCondition(column: "a", op: op, value: value)], matchAll: true), columns: [ColumnInfo(name: "a", typeName: type, kind: kind)])
            return String(text.dropFirst("SELECT COUNT(*) FROM `d`.`t` WHERE ".count))
        }
        #expect(try count(.equals, "it's") == #"`a` = 'it\'s'"# && count(.contains, "50%") == "CONTAINS_SUBSTR(`a`, '50%')" && count(.notContains, "x") == "NOT CONTAINS_SUBSTR(`a`, 'x')")
        #expect(try count(.startsWith, "Ab") == "STARTS_WITH(LOWER(CAST(`a` AS STRING)), LOWER('Ab'))" && count(.endsWith, "x") == "ENDS_WITH(LOWER(CAST(`a` AS STRING)), LOWER('x'))")
        #expect(try count(.greaterThan, "5", "INT64", .integer) == "`a` > 5" && count(.equals, "NaN", "FLOAT64", .decimal) == "`a` = CAST('nan' AS FLOAT64)" && count(.lessThan, "2026-01-01", "TIMESTAMP", .temporal) == "`a` < TIMESTAMP '2026-01-01'")
        #expect(try count(.equals, #"{"a":1}"#, "JSON", .json) == #"TO_JSON_STRING(`a`) = '{"a":1}'"# && count(.inList, "1, 2", "NUMERIC", .decimal) == "`a` IN (NUMERIC '1', NUMERIC '2')" && count(.equals, "yes", "BOOL", .boolean) == "`a` = TRUE")
        #expect(try builder.browse(BrowseRequest(object: ObjectRef(schema: "d", name: "v"), sort: [SortOrder(column: "a")], limit: 5)) == "SELECT * FROM `d`.`v` ORDER BY `a` ASC LIMIT 5")
    }

    @Test func aWrittenFilterStaysInsideItsBrackets() throws {
        func filter(_ text: String) throws -> String { try builder.count(ObjectRef(name: "t"), filter: .raw(text)) }
        for text in ["a = 1", "a = 'it\\'s )'", "a = '''it's ) '''", "a = \"\"\"\")\"\"\"", "a = r'\\)'", "a IN UNNEST([1, 2])", "`a\\`)` = 1", "a = '' OR b = ''", "REGEXP_CONTAINS(a, r'^\\(')"] {
            #expect(try filter(text) == "SELECT COUNT(*) FROM `t` WHERE (\(text))", "\(text)")
        }
        for text in ["a = 1) OR (1 = 1", "a = 'x\\'", "a = '''x'", "a = ''''", "a = 1 # x", "a = 1 -- x", "a = 1; SELECT 1", "a = @x", "a = ?", "`a = 1", "a = 'b''''c)'"] { #expect(throws: DBError.self, "\(text)") { try filter(text) } }
    }

    @Test func readsWhatTheUserTypes() throws {
        func parse(_ text: String, _ type: String, _ kind: ValueKind) throws -> DBValue { try ValueParser.parse(text, for: ColumnInfo(name: "a", typeName: type, kind: kind), dialect: .bigquery) }
        #expect(try parse("9223372036854775807", "INT64", .integer) == .int(.max) && parse("1.5", "NUMERIC", .decimal) == .decimal("1.5") && parse("inf", "FLOAT64", .decimal) == .double(.infinity) && parse("x", "STRING(1)", .text) == .text("x"))
        #expect(try parse("true", "BOOL", .boolean) == .bool(true) && parse("2026-01-01", "DATE", .temporal) == .temporal("2026-01-01"))
        for (text, type, kind) in [("9223372036854775808", "INT64", ValueKind.integer), ("inf", "NUMERIC", .decimal), ("2026-13-01", "DATE", .temporal), ("[1]", "ARRAY<INT64>", .array)] { #expect(throws: DBError.self) { try parse(text, type, kind) } }
    }
}
