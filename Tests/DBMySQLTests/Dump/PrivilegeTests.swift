import DBCore
import Foundation
import Testing
@testable import DBMySQL

private let relations = "This user may not see all the tables and views of the database. The server does not say which ones it hides, and they are not in the copy."
private func hidden(_ things: String) -> String { "This user may not see all the \(things). The server does not say which ones it hides, and they are not in the copy." }

private let shop = FakeShop(
    tables: [.init(name: "orders", rows: [["1"]]), .init(name: "totals", type: "VIEW", engine: nil, definition: "CREATE VIEW `totals` AS select 1 AS `id`")],
    code: [.init(kind: "TRIGGER", name: "stamp", definition: "CREATE TRIGGER `stamp` BEFORE INSERT ON `orders` FOR EACH ROW SET @a = 1", table: "orders"),
           .init(kind: "FUNCTION", name: "tax", definition: "CREATE FUNCTION `tax`() RETURNS int RETURN 1")])

/// What a copy leaves out because of the user is always in its report.
@Suite(.timeLimit(.minutes(1))) struct PrivilegeTests {
    @Test(arguments: [
        (["GRANT ALL PRIVILEGES ON *.* TO `root`@`%` WITH GRANT OPTION"], []),
        (["GRANT USAGE ON *.* TO `ana`@`%`", "GRANT ALL PRIVILEGES ON `shop`.* TO `ana`@`%`"], []),
        (["GRANT SELECT, TRIGGER, EVENT, SHOW VIEW ON *.* TO `ana`@`%`"], []),
        (["GRANT SHOW_ROUTINE ON *.* TO `ana`@`%`", "GRANT SELECT, SHOW VIEW, EVENT, TRIGGER ON `shop`.* TO `ana`@`%`"], []),
        // As MySQL 5.7 writes them.
        (["GRANT SELECT, EXECUTE, SHOW VIEW, EVENT, TRIGGER ON `sh\\_p`.* TO 'ana'@'%'"], [relations, hidden("triggers, procedures and functions, and events")]),
        (["GRANT SELECT, EXECUTE, SHOW VIEW, EVENT, TRIGGER ON `s%_p`.* TO 'ana'@'%'"], []),
        (["GRANT SELECT, SHOW VIEW ON `shop`.* TO `ana`@`%`"], [hidden("triggers, procedures and functions, and events")]),
        (["GRANT SELECT ON *.* TO `ana`@`%`"], [hidden("triggers and events")]),
        (["GRANT SELECT ON `shop`.`orders` TO `ana`@`%`"], [relations, hidden("triggers, procedures and functions, and events")]),
        (["GRANT SELECT (`id`), INSERT (`id`) ON `shop`.`orders` TO `ana`@`%`"], [relations, hidden("triggers, procedures and functions, and events")]),
        (["GRANT ALL PRIVILEGES ON `shop2`.* TO `ana`@`%`"], [relations, hidden("triggers, procedures and functions, and events")]),
        // `partial_revokes`
        (["GRANT ALL PRIVILEGES ON *.* TO `ana`@`%`", "REVOKE SELECT ON `shop`.* FROM `ana`@`%`"], [relations]),
        (["GRANT ALL PRIVILEGES ON *.* TO `ana`@`%`", "REVOKE SELECT ON `mysql`.* FROM `ana`@`%`"], []),
        (["GRANT `reader`@`%` TO `ana`@`%`", "GRANT PROXY ON ''@'' TO 'root'@'localhost' WITH GRANT OPTION", "what is this", ""], [relations, hidden("triggers, procedures and functions, and events")]),
    ]) func grants(lines: [String], expected: [String]) async throws {
        var other = shop
        other.grants = lines
        #expect(try await dump(other).report.warnings == expected)
    }

    @Test func serverThatDoesNotSayTheGrants() async throws {
        var other = shop
        other.override = { sql, _ in sql.hasPrefix("SHOW GRANTS") ? .error(1141, "There is no such grant defined") : nil }
        #expect(try await dump(other).report.warnings == [relations, hidden("triggers, procedures and functions, and events")])
    }

    /// One of the last ones can take back what the first ones give, so reading a part would be a guess.
    @Test func moreGrantsThanItReads() async throws {
        var other = shop
        for extra in [[String](repeating: "GRANT USAGE ON *.* TO `ana`@`%`", count: 10_000), [String(repeating: "x", count: 100_000)]] {
            other.grants = shop.grants + extra
            #expect(try await dump(other).report.warnings.count == 2)
        }
    }

    /// The privileges of the roles in use count too, and the server gives them only when they have a name.
    @Test func roles() async throws {
        var other = shop
        other.override = { sql, _ in
            switch sql {
            case "SELECT CURRENT_ROLE()": .rows(FakeShop.text("CURRENT_ROLE()"), [["`all`@`%`,`x`@`%`"]])
            case "SHOW GRANTS FOR CURRENT_USER() USING `all`@`%`,`x`@`%`": .rows(FakeShop.text("Grants"), [["GRANT ALL PRIVILEGES ON *.* TO `ana`@`%`"]])
            case "SHOW GRANTS": .rows(FakeShop.text("Grants"), [["GRANT USAGE ON *.* TO `ana`@`%`"]])
            default: nil
            }
        }
        #expect(try await dump(other).report.warnings.isEmpty)
        // This text goes in a statement, so it cannot be anything else.
        let server = try await FakeShop(tables: shop.tables, override: { sql, _ in
            sql == "SELECT CURRENT_ROLE()" ? .rows(FakeShop.text("x"), [["`a`@`%`; DROP TABLE orders"]]) : nil
        }).start()
        _ = try await dump(try await connect(server))
        #expect(!server.statements.contains { $0.contains("DROP") })
    }

    @Test func rolesOfMariaDB() async throws {
        var other = shop
        other.grants = ["GRANT USAGE ON *.* TO `ana`@`%`"]
        let version = FakeServer.Options(version: "11.4.2-MariaDB")
        other.override = { sql, _ in sql == "SHOW GRANTS FOR CURRENT_ROLE" ? .rows(FakeShop.text("Grants"), [["GRANT ALL PRIVILEGES ON `shop`.* TO `all`"]]) : nil }
        #expect(try await dump(other, DumpRequest(format: .sql), version).report.warnings.isEmpty)
        other.override = { sql, _ in sql == "SHOW GRANTS FOR CURRENT_ROLE" ? .error(1141, "There is no such grant defined") : nil }
        #expect(try await dump(other, DumpRequest(format: .sql), version).report.warnings.count == 2)
    }

    @Test func triggersOfChosenTables() async throws {
        let request = DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")])
        var other = shop
        other.grants = ["GRANT SELECT ON `shop`.* TO `ana`@`%`", "GRANT TRIGGER ON `shop`.`orders` TO `ana`@`%`"]
        #expect(try await dump(other, request).report.warnings == [onlyTheChosen])
        other.grants = ["GRANT SELECT ON `shop`.* TO `ana`@`%`"]
        #expect(try await dump(other, request).report.warnings == [onlyTheChosen, hidden("triggers")])
        #expect(try await dump(other, DumpRequest(format: .sql, objects: request.objects, content: .dataOnly)).report.warnings.isEmpty, "it has no triggers")
    }

    // MARK: Refusals

    @Test func definitionsThatTheUserCannotRead() async throws {
        var other = shop
        other.tables[0].errors = ["SHOW CREATE TABLE": (1142, "SHOW command denied to user 'ana'@'%' for table 'orders'")]
        other.tables[1].errors = ["SHOW CREATE VIEW": (1142, "SHOW VIEW command denied to user 'ana'@'%' for table 'totals'")]
        other.code[1].definition = nil
        for content in [DumpContent.structureAndData, .structureOnly] {
            let copy = try await dump(other, DumpRequest(format: .sql, content: content))
            #expect(copy.report.warnings == ["Not in the copy, because this user cannot read how they are defined: “orders”, “totals” and “tax”."])
            #expect(copy.report.objects == 1)
            #expect(try !copy.file.text.contains("orders` (") && !copy.file.text.contains("totals") && !copy.file.text.contains("tax"))
        }
        // By its name it is an error, and not a warning in a copy that has nothing.
        let error = await failure { try await dump(other, DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")])) }
        #expect(error?.localizedDescription == "“orders” could not be copied. SHOW command denied to user 'ana'@'%' for table 'orders' (1142)")
    }

    @Test func rowsThatTheUserCannotRead() async throws {
        var other = shop
        other.tables[0].errors = ["SELECT": (1142, "SELECT command denied to user 'ana'@'%' for table 'orders'")]
        let copy = try await dump(other)
        #expect(copy.report.warnings == ["The copy does not have the rows of “orders”: this user cannot read them."])
        #expect(try copy.file.text.contains("CREATE TABLE `orders`"))
        #expect(await failure { try await dump(other, DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")])) } != nil)
    }

    /// `SHOW FIELDS` leaves out the columns that the user may not read, without a word. The rows would lose them in silence.
    @Test func columnsThatTheServerHides() async throws {
        var other = shop
        other.tables[0].definition = "CREATE TABLE `orders` (\n  `id` int CHECK (`id` > (0)),\n  `secret` decimal(10,2) DEFAULT '1,(',\n  PRIMARY KEY (`id`,`secret`),\n  KEY `k` (`secret`)\n) PARTITION BY HASH (`id`)"
        let content = [DumpContent.structureAndData, .dataOnly]
        for content in content {
            let copy = try await dump(other, DumpRequest(format: .sql, content: content))
            #expect(copy.report.warnings == ["The copy does not have the rows of “orders”: this user cannot read them."])
            #expect(try !copy.file.text.contains("INSERT INTO"))
        }
        let error = await failure { try await dump(other, DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")], content: .dataOnly)) }
        #expect(error?.localizedDescription == "“orders” could not be copied. This user cannot read all its columns. (1143)")
    }

    @Test func listsThatTheServerRefuses() async throws {
        var other = shop
        other.override = { sql, _ in sql.contains("information_schema.EVENTS") ? .error(1109, "Unknown table 'EVENTS' in information_schema") : nil }
        #expect(try await dump(other).report.warnings == ["Not in the copy, because the server could not list them: events. Unknown table 'EVENTS' in information_schema"])
        other.override = { sql, _ in sql.contains("information_schema.TABLES") ? .error(1044, "Access denied") : nil }
        #expect(await failure { try await dump(other) } != nil, "without the tables there is no copy")
    }

    // MARK: Definitions that are not safe

    /// Whoever restores the file with `mysql` runs the commands in it, and the definitions come from the server.
    @Test(arguments: [
        "CREATE FUNCTION `tax`() RETURNS int RETURN 1\n\\! touch /tmp/x", "CREATE FUNCTION `tax`() RETURNS int RETURN 'x", "DROP TABLE orders", "", "CREATE FUNCTION tax() /* RETURN 1",
        "CREATE FUNCTION tax() RETURNS int /*!50003 RETURN 1", "CREATE FUNCTION tax() RETURNS int /*!50003 \\! ls */ RETURN 1", "CREATE FUNCTION tax() RETURNS int /*!999999 \\! ls */ RETURN 1",
        "CREATE FUNCTION tax() RETURNS int /*M!999999\\- ls */ RETURN 1", "CREATE FUNCTION tax() RETURNS int RETURN `a",
    ]) func untrustedCode(definition: String) async throws {
        var other = shop
        other.code[1].definition = definition
        let copy = try await dump(other)
        #expect(copy.report.warnings == ["Not in the copy, because what the server gives as their definition is not one valid statement: “tax”."])
        #expect(try !copy.file.text.contains("tax") && !copy.file.text.contains("\\!"))
        #expect(copy.report.objects == 3)
    }

    /// `"a\"` is a whole name with `ANSI_QUOTES`, and the start of a string without it.
    @Test func quotesThatDependOnTheMode() async throws {
        var other = shop
        other.code[1].sqlMode = "ANSI_QUOTES"
        for definition in [#"CREATE FUNCTION tax() RETURNS int RETURN "a\" \! touch x -- ""#, #"CREATE FUNCTION tax() RETURNS int RETURN "x\"'\'' \! touch x -- "'"#] {
            other.code[1].definition = definition
            #expect(try await dump(other).report.warnings.count == 1, "\(definition)")
        }
        // Nothing here depends on it.
        other.code[1].definition = #"CREATE FUNCTION tax() RETURNS text RETURN CONCAT('\n', "a")"#
        #expect(try await dump(other).report.warnings.isEmpty)
        // Without escapes, this is a whole string.
        other.code[1].sqlMode = "NO_BACKSLASH_ESCAPES"
        other.code[1].definition = #"CREATE FUNCTION tax() RETURNS text RETURN '\'"#
        let copy = try await dump(other)
        #expect(copy.report.warnings.isEmpty)
        #expect(try copy.file.statements.map { String(decoding: $0, as: UTF8.self) }.contains(#"CREATE FUNCTION tax() RETURNS text RETURN '\'"#))
    }

    @Test func untrustedTablesAndViews() async throws {
        var other = shop
        other.tables[0].definition = "CREATE TABLE `orders` (`id` int); DROP TABLE users"
        other.tables[1].definition = "CREATE VIEW `totals` AS select 1 AS `id`; SELECT 1"
        #expect(try await dump(other).report.warnings == ["Not in the copy, because what the server gives as their definition is not one valid statement: “orders” and “totals”."])
        let error = await failure { try await dump(other, DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")])) }
        #expect(error == .protocolViolation("“orders” could not be copied: the definition that the server gives is not one valid TABLE statement."))
    }

    @Test func definitionsWithoutAnEnd() async throws {
        var other = shop
        other.tables[0].definition = "CREATE TABLE `orders` (`id` int COMMENT '" + String(repeating: "x", count: 9 << 20) + "')"
        #expect(try await dump(other).report.warnings == ["Not in the copy, because what the server gives as their definition is not one valid statement: “orders”."])
    }

    @Test func textThatWasLost() async throws {
        let server = try await FakeShop(tables: shop.tables, override: { sql, _ in
            sql == "SHOW CREATE TABLE `orders`" ? .rows(FakeShop.text("Table", "Create Table"), [["orders", .bytes(Array("CREATE TABLE `orders` (`id` int COMMENT '".utf8) + [0xFF] + Array("')".utf8))]]) : nil
        }).start()
        #expect(try await dump(try await connect(server)).report.warnings == ["Not in the copy, because what the server gives as their definition is not one valid statement: “orders”."])
    }

    /// A line end in a name would turn the rest of it into code.
    @Test func namesInComments() async throws {
        let table = FakeShop.Table(name: "a\n\\! ls\u{2028}b", definition: "CREATE TABLE `a\n\\! ls\u{2028}b` (`id` int)")
        let text = try await dump(FakeShop(tables: [table])).file.text
        #expect(text.contains("-- Definition of table `a\u{FFFD}\\! ls\u{FFFD}b`\n"))
        let hidden = FakeShop.Table(name: "a\n\u{1B}[2J", type: "SOMETHING")
        #expect(try await dump(FakeShop(tables: [hidden])).report.warnings.first == "Not in the copy, because this app does not know what they are: “a\u{FFFD}\u{FFFD}[2J”.")
        #expect(text.contains("INSERT") == false && text.contains("CREATE TABLE `a\n\\! ls\u{2028}b` (`id` int);\n"))
    }
}
