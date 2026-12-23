import DBCore
import Foundation
import Testing

private let columns = [
    ColumnInfo(name: "id", typeName: "int8", kind: .integer, isNullable: false, isPrimaryKey: true, isGenerated: true),
    ColumnInfo(name: "name", typeName: "text", kind: .text),
    ColumnInfo(name: "price", typeName: "numeric(10,2)", kind: .decimal),
    ColumnInfo(name: "ratio", typeName: "real", kind: .decimal),
    ColumnInfo(name: "active", typeName: "bool", kind: .boolean),
    ColumnInfo(name: "created", typeName: "timestamptz", kind: .temporal),
    ColumnInfo(name: "meta", typeName: "jsonb", kind: .json),
    ColumnInfo(name: "raw", typeName: "json", kind: .json),
    ColumnInfo(name: "blob", typeName: "bytea", kind: .binary),
    ColumnInfo(name: "mood", typeName: "mood", kind: .enumeration, enumValues: ["ok", "sad"]),
]
private let users = ObjectRef(schema: "public", name: "users")

/// WHERE body for one condition.
private func condition(_ column: String, _ op: FilterOperator, _ value: String = "", dialect: SQLDialect = .postgres, known: Bool = true) throws -> String {
    let filter = RowFilter.conditions([FilterCondition(column: column, op: op, value: value)], matchAll: true)
    let sql = try SQLBuilder(dialect: dialect).count(ObjectRef(name: "t"), filter: filter, columns: known ? columns : [])
    return String(sql.split(separator: " WHERE ", maxSplits: 1)[1])
}

private func mysqlCondition(_ column: ColumnInfo, _ op: FilterOperator, _ value: String) throws -> String {
    let filter = RowFilter.conditions([FilterCondition(column: column.name, op: op, value: value)], matchAll: true)
    let sql = try SQLBuilder(dialect: .mysql).count(ObjectRef(name: "t"), filter: filter, columns: [column])
    return String(sql.split(separator: " WHERE ", maxSplits: 1)[1])
}

@Suite("SQL builder: browsing")
struct SQLBrowseTests {
    let postgres = SQLBuilder(dialect: .postgres)
    let mysql = SQLBuilder(dialect: .mysql)

    @Test func browse() throws {
        #expect(try postgres.browse(BrowseRequest(object: users)) == #"SELECT * FROM "public"."users" LIMIT 300"#)
        #expect(try mysql.browse(BrowseRequest(object: ObjectRef(name: "users"), offset: 600, limit: 100)) == "SELECT * FROM `users` LIMIT 100 OFFSET 600")
        #expect(try postgres.browse(BrowseRequest(object: users, offset: -5, limit: -1)) == #"SELECT * FROM "public"."users" LIMIT 0"#)
    }

    @Test func sortBreaksTiesWithThePrimaryKey() throws {
        let byName = BrowseRequest(object: users, sort: [SortOrder(column: "name", ascending: false)], limit: 10)
        #expect(try postgres.browse(byName, columns: columns) == #"SELECT * FROM "public"."users" ORDER BY "name" DESC, "id" ASC LIMIT 10"#)
        #expect(try postgres.browse(byName) == #"SELECT * FROM "public"."users" ORDER BY "name" DESC LIMIT 10"#)
        let byKey = BrowseRequest(object: users, sort: [SortOrder(column: "id")], limit: 10)
        #expect(try postgres.browse(byKey, columns: columns) == #"SELECT * FROM "public"."users" ORDER BY "id" ASC LIMIT 10"#)
    }

    @Test func count() throws {
        #expect(try postgres.count(users) == #"SELECT COUNT(*) FROM "public"."users""#)
        #expect(try mysql.count(ObjectRef(name: "users"), filter: .raw("id > 5")) == "SELECT COUNT(*) FROM `users` WHERE (id > 5)")
    }

    @Test func conditionsAreCombined() throws {
        let conditions = [FilterCondition(column: "id", op: .greaterThan, value: "5"), FilterCondition(column: "zzz", value: "1", isEnabled: false),
                          FilterCondition(column: "name", op: .isNull)]
        #expect(try postgres.count(users, filter: .conditions(conditions, matchAll: true), columns: columns).hasSuffix(#"WHERE "id" > 5 AND "name" IS NULL"#))
        #expect(try postgres.count(users, filter: .conditions(conditions, matchAll: false), columns: columns).hasSuffix(#"WHERE "id" > 5 OR "name" IS NULL"#))
        #expect(try !postgres.count(users, filter: .conditions([], matchAll: true)).contains("WHERE"))
    }

    @Test func comparisons() throws {
        #expect(try condition("id", .equals, " 42 ") == #""id" = 42"#)
        #expect(try condition("id", .notEquals, "42") == #""id" <> 42"#)
        #expect(try condition("id", .lessThan, "4.5") == #""id" < 4.5"#)
        #expect(try condition("id", .lessOrEqual, "-1") == #""id" <= -1"#)
        #expect(try condition("price", .greaterOrEqual, "1e3") == #""price" >= 1e3"#)
        #expect(try condition("ratio", .equals, "0.1") == #""ratio" = '0.1'::real"#)
        #expect(try condition("price", .equals, "NaN") == #""price" = 'NaN'"#)
        #expect(try condition("name", .equals, "O'Hara ") == #""name" = 'O''Hara '"#)
        #expect(try condition("name", .equals, "") == #""name" = ''"#)
        #expect(try condition("active", .equals, "Yes") == #""active" = TRUE"#)
        #expect(try condition("active", .equals, "false", dialect: .mysql) == "`active` = 0")
        #expect(try condition("created", .greaterThan, "2026-01-01") == #""created" > '2026-01-01'::timestamptz"#)
        #expect(try condition("mood", .equals, "ok") == #""mood" = 'ok'"#)
        #expect(try condition("blob", .equals, "0x00ff") == #""blob" = E'\\x00ff'::bytea"#)
        #expect(try condition("meta", .equals, "{}") == #""meta" = '{}'::jsonb"#)
        #expect(try condition("raw", .equals, "{}") == #""raw"::text = '{}'"#)
        #expect(try condition("raw", .equals, "{}", dialect: .mysql) == "CAST(`raw` AS CHAR) = '{}'")
        #expect(try condition("id", .isNotNull) == #""id" IS NOT NULL"#)
        #expect(try condition("id", .equals, "42", known: false) == #""id" = '42'"#)
    }

    @Test(arguments: ["abc", "", "1 OR 1=1", "1;DROP TABLE x", "0x10", "1,000", "--1", "1e", "٣"])
    func numericColumnsRejectOtherText(_ value: String) {
        #expect(throws: DBError.self) { try condition("id", .equals, value) }
        #expect(throws: DBError.self) { try condition("price", .greaterThan, value, dialect: .mysql) }
    }

    @Test func otherInvalidConditions() {
        #expect(throws: DBError.self) { try condition("active", .equals, "maybe") }
        #expect(throws: DBError.self) { try condition("", .equals, "1") }
        #expect(throws: DBError.self) { try condition("name", .contains, "") }
        #expect(throws: DBError.self) { try condition("name", .inList, " , ") }
        #expect(throws: DBError.self) { try condition("id", .inList, "1, x") }
    }

    /// MySQL compares a FLOAT as the double 3.140000104904175, so the bare column never equals the 3.14 that it shows.
    @Test(arguments: ["float", "float(7,2)", "FLOAT UNSIGNED"])
    func floatsOfMySQLAreComparedAsShown(_ typeName: String) throws {
        let column = ColumnInfo(name: "f", typeName: typeName, kind: .decimal)
        #expect(try mysqlCondition(column, .equals, "3.14") == "CONCAT(`f`) = 3.14")
        #expect(try mysqlCondition(column, .notEquals, " 3.14 ") == "CONCAT(`f`) <> 3.14")
        #expect(try mysqlCondition(column, .lessOrEqual, "3.14") == "CONCAT(`f`) <= 3.14")
        #expect(try mysqlCondition(column, .inList, "3.14, 1e20") == "CONCAT(`f`) IN (3.14, 1e20)")
        #expect(try mysqlCondition(column, .isNull, "") == "`f` IS NULL")
        #expect(try mysqlCondition(ColumnInfo(name: "d", typeName: "double", kind: .decimal), .equals, "3.14") == "`d` = 3.14")
    }

    /// The grid shows the bits of the byte 0x05 as 00000101, and an edit writes them as b'00000101'.
    @Test func bitsOfMySQLAreComparedAsBits() throws {
        let column = ColumnInfo(name: "flags", typeName: "bit(8)", kind: .other)
        #expect(try mysqlCondition(column, .equals, " 00000101") == "`flags` = b'00000101'")
        #expect(try mysqlCondition(column, .lessThan, "101") == "`flags` < b'101'")
        #expect(try mysqlCondition(column, .inList, "101, '1'") == "`flags` IN (b'101', b'1')")
        for text in ["5", "", "0x5", "b'1'", "1 OR 1=1"] {
            #expect(throws: DBError.syntax(message: "Type the bits as 0 and 1, for example 101.", position: nil)) { try mysqlCondition(column, .equals, text) }
        }
        #expect(try mysqlCondition(column, .isNotNull, "") == "`flags` IS NOT NULL")
    }

    @Test func patterns() throws {
        #expect(try condition("name", .contains, "ana") == #""name"::text ILIKE '%ana%'"#)
        #expect(try condition("name", .notContains, "ana") == #""name"::text NOT ILIKE '%ana%'"#)
        #expect(try condition("name", .startsWith, "ana", dialect: .mysql) == "`name` LIKE 'ana%'")
        #expect(try condition("id", .endsWith, "42") == #""id"::text ILIKE '%42'"#)
    }

    @Test func wildcardsInTheValueAreLiteral() throws {
        #expect(try condition("name", .contains, "50%_!") == #""name"::text ILIKE '%50!%!_!!%' ESCAPE '!'"#)
        #expect(try condition("name", .startsWith, #"C:\x"#) == #""name"::text ILIKE E'C:\\x%' ESCAPE '!'"#)
        #expect(try condition("name", .endsWith, #"\"#, dialect: .mysql) == #"`name` LIKE '%\\' ESCAPE '!'"#)
        #expect(try condition("name", .contains, "wow!") == #""name"::text ILIKE '%wow!%'"#)
        #expect(try condition("name", .contains, "%\u{301}") == "\"name\"::text ILIKE '%!%\u{301}%' ESCAPE '!'")
    }

    @Test func lists() throws {
        #expect(try condition("id", .inList, "1, 2,3 ,") == #""id" IN (1, 2, 3)"#)
        #expect(try condition("name", .inList, #"a, 'b, c', "d", 'it''s', '70s, ''"#) == #""name" IN ('a', 'b, c', 'd', 'it''s', '''70s', '')"#)
    }
}

@Suite("SQL builder: raw filters")
struct RawFilterTests {
    private func body(_ text: String, _ dialect: SQLDialect = .postgres) throws -> String {
        let sql = try SQLBuilder(dialect: dialect).count(ObjectRef(name: "t"), filter: .raw(text))
        return sql.split(separator: " WHERE ", maxSplits: 1).dropFirst().joined()
    }

    @Test func accepted() throws {
        #expect(try body("id > 5 OR (name = 'a')") == "(id > 5 OR (name = 'a'))")
        #expect(try body("  \n") == "")
        #expect(try body("WHERE id = 1") == "(id = 1)")
        #expect(try body("where(id = 1)") == "((id = 1))")
        #expect(try body("wherever = 1") == "(wherever = 1)")
        for text in ["name = 'a;b)('", "name = 'it''s)'", #"name = E'it\'s)'"#, #"path = 'C:\'"#, #""we;ird)" = 1"#, "x = $$ ) ; $$", "x = $a$ $$ ) $a$",
                     "x = $1", "a$b = 1", #"d > date'2026-01-01' AND p = 'x\'"#, "tags @> '{a}' AND doc #>> '{a}' = 'b'", "a - -1 > 0", "x = E'a'\n'\\')'"] {
            #expect(try body(text) == "(\(text))", "\(text)")
        }
        for text in [#"name = 'it\'s)'"#, #"name = "a;)""#, "`we;ird)` = 1", #"name = 'a\\'"#] {
            #expect(try body(text, .mysql) == "(\(text))", "\(text)")
        }
    }

    @Test(arguments: [
        "1=1) OR (1=1", ")", "(", "id = 1; DROP TABLE x", "id = 1;", "name = 'open", "name = 'a' -- ", "id = 1 /* x */", "id = 1 --", #"path = 'C:\' ) OR ('"#,
        #""open = 1"#, "x = $$ open", "x = $a$ open $$", "x = 'a\0'; ", "\0", #"d > date'\') OR (1=1 --'"#, "x = E'a'\n'\\' || ' ) OR (x = 'y'",
    ])
    func rejectedByPostgres(_ text: String) {
        #expect(throws: DBError.self) { try body(text) }
    }

    @Test(arguments: ["id = 1 # x", "id = 1 /*! OR 1=1 */", "id = 1 -- x", #"name = 'a\\') OR (name = 'b'"#, "`open = 1", "name = \"open", "1) OR (1", "x = $$ ) $$"])
    func rejectedByMySQL(_ text: String) {
        #expect(throws: DBError.self) { try body(text, .mysql) }
    }

    @Test func mistakesHaveAPosition() {
        #expect(throws: DBError.syntax(message: "A filter cannot contain “;”.", position: 12)) { try body(" 🛒 = 'a;' x; y") }
    }

    @Test func hostileFiltersNeverCrash() {
        var generator = SplitMix(seed: 9)
        let pieces = ["'", "\\", "\"", "`", "$", "$a$", "(", ")", "E", "-", "/", "*", "#", " ", "\n", "x", "1", "é", "\u{301}", "where ", ";"]
        for _ in 0..<5_000 {
            let text = (0..<Int.random(in: 0...12, using: &generator)).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
            for dialect in SQLDialect.allCases { _ = try? body(text, dialect) }
        }
    }
}

@Suite("SQL builder: changes")
struct SQLChangeTests {
    private func statements(_ change: RowChange, _ dialect: SQLDialect = .postgres) throws -> String {
        let all = try SQLBuilder(dialect: dialect).statements(for: ChangeSet(object: users, columns: columns, changes: [change]))
        return try #require(all.count == 1 ? all[0] : nil)
    }

    @Test func insert() throws {
        #expect(try statements(.insert(values: ["name": .text("O'Hara"), "active": .bool(true), "price": .decimal("9.90"), "meta": .json("{}")]))
            == #"INSERT INTO "public"."users" ("name", "price", "active", "meta") VALUES ('O''Hara', 9.90, TRUE, '{}'::jsonb)"#)
        #expect(try statements(.insert(values: [:])) == #"INSERT INTO "public"."users" DEFAULT VALUES"#)
        #expect(try statements(.insert(values: [:]), .mysql) == "INSERT INTO `public`.`users` () VALUES ()")
    }

    @Test func update() throws {
        #expect(try statements(.update(identity: ["id": .int(7)], values: ["name": .null, "created": .temporal("2026-01-01 00:00:00+00")]))
            == #"UPDATE "public"."users" SET "name" = NULL, "created" = '2026-01-01 00:00:00+00'::timestamptz WHERE "id" = 7"#)
        #expect(try statements(.update(identity: ["name": .text("a"), "id": .int(7)], values: ["blob": .bytes(Data([1]))]), .mysql)
            == "UPDATE `public`.`users` SET `blob` = X'01' WHERE `id` = 7 AND `name` = 'a'")
    }

    /// A bare FLOAT column in the WHERE would match no row, and the save would fail.
    @Test func rowsWithAFloatInTheirKeyAreFound() throws {
        let key = [ColumnInfo(name: "id", typeName: "int", kind: .integer), ColumnInfo(name: "size", typeName: "float", kind: .decimal)]
        let changes: [RowChange] = [.update(identity: ["id": .int(1), "size": .decimal("3.14")], values: ["size": .decimal("2.5")]),
                                    .delete(identity: ["size": .decimal("3.14")])]
        #expect(try SQLBuilder(dialect: .mysql).statements(for: ChangeSet(object: ObjectRef(name: "t"), columns: key, changes: changes)) == [
            "UPDATE `t` SET `size` = 2.5 WHERE `id` = 1 AND CONCAT(`size`) = 3.14", "DELETE FROM `t` WHERE CONCAT(`size`) = 3.14",
        ])
    }

    @Test func delete() throws {
        #expect(try statements(.delete(identity: ["id": .int(7)])) == #"DELETE FROM "public"."users" WHERE "id" = 7"#)
    }

    @Test func oneStatementPerChangeInOrder() throws {
        let changes = ChangeSet(object: users, columns: columns, changes: [.delete(identity: ["id": .int(2)]), .insert(values: ["id": .int(2)])])
        let all = try SQLBuilder(dialect: .postgres).statements(for: changes)
        #expect(all.map { $0.prefix(6) } == ["DELETE", "INSERT"])
    }

    @Test(arguments: [
        RowChange.update(identity: [:], values: ["name": .text("x")]), .delete(identity: [:]), .delete(identity: ["id": .null]),
        .update(identity: ["id": .int(1)], values: [:]), .insert(values: ["nope": .int(1)]), .delete(identity: ["nope": .int(1)]),
        .insertDocument(json: "{}"), .replaceDocument(identity: ["id": .int(1)], json: "{}"),
    ])
    func rejected(_ change: RowChange) {
        #expect(throws: DBError.self) { try statements(change) }
        #expect(throws: DBError.self) { try statements(change, .mysql) }
    }

    @Test func identityColumns() {
        func structure(_ columns: [ColumnInfo], _ indexes: [IndexInfo] = []) -> [String] {
            ObjectStructure(ref: users, columns: columns, indexes: indexes).identityColumns
        }
        let email = ColumnInfo(name: "email", typeName: "text", kind: .text, isNullable: false)
        let nick = ColumnInfo(name: "nick", typeName: "text", kind: .text)
        #expect(structure(columns) == ["id"])
        #expect(structure([email, nick], [IndexInfo(name: "a", columns: ["email"], isUnique: true)]) == ["email"])
        #expect(structure([email, nick], [IndexInfo(name: "a", columns: ["nick"], isUnique: true)]).isEmpty)
        #expect(structure([email, nick], [IndexInfo(name: "a", columns: ["email"], isUnique: true, predicate: "x > 1")]).isEmpty)
        #expect(structure([email, nick], [IndexInfo(name: "a", columns: ["lower(email)"], isUnique: true)]).isEmpty)
    }
}
