import DBCore
import Foundation
import Testing
@testable import DBMySQL

private func columns(_ names: String...) -> [FakeColumn] { names.map { FakeColumn(name: $0) } }

@Suite(.timeLimit(.minutes(1))) struct SchemaTests {
    @Test func databases() async throws {
        let server = try await FakeServer { sql, _ in
            sql == "SHOW DATABASES" ? .rows(columns("Database"), [["information_schema"], ["mysql"], ["shop"], ["zoo"]]) : nil
        }
        #expect(try await connect(server).listDatabases() == ["shop", "zoo", "information_schema", "mysql"])
        #expect(try await connect(server).listSchemas().isEmpty)
    }

    @Test func objects() async throws {
        let server = try await FakeServer { sql, _ in
            guard sql.contains("information_schema.TABLES") else { return nil }
            let size = FakeColumn(name: "n", type: 8, length: 21, characterSet: 63, flags: 32)
            return .rows(columns("TABLE_NAME", "TABLE_TYPE") + [size, size] + columns("TABLE_COMMENT"), [
                ["broken", "VIEW", nil, nil, "View 'shop.broken' references invalid table(s)"], ["orders", "BASE TABLE", "1200", "98304", "Every sale"],
                ["report", "VIEW", nil, nil, "VIEW"], ["seq", "SEQUENCE", "1", "0", ""], ["versions", "SYSTEM VERSIONED", "18446744073709551615", nil, ""],
            ])
        }
        let session = try await connect(server)
        #expect(try await session.listObjects(schema: nil) == [
            ObjectInfo(ref: ObjectRef(name: "broken", kind: .view), comment: "View 'shop.broken' references invalid table(s)"),
            ObjectInfo(ref: ObjectRef(name: "orders"), estimatedRows: 1200, sizeBytes: 98304, comment: "Every sale"),
            ObjectInfo(ref: ObjectRef(name: "report", kind: .view)),
            ObjectInfo(ref: ObjectRef(name: "versions"), estimatedRows: .max),
        ])
        #expect(server.statements.last?.contains("TABLE_SCHEMA = DATABASE()") == true)
        _ = try await session.listObjects(schema: "it's")
        #expect(server.statements.last?.contains("TABLE_SCHEMA = 'it''s'") == true)
    }

    private static let columnNames = columns("COLUMN_NAME", "DATA_TYPE", "COLUMN_TYPE", "IS_NULLABLE", "COLUMN_DEFAULT", "COLUMN_KEY", "EXTRA", "COLUMN_COMMENT")

    /// Rows as MySQL 8 gives them.
    private static let catalog: @Sendable (String, FakeConnection) async throws -> FakeReply? = { sql, _ in
        if sql.contains("information_schema.COLUMNS") {
            guard sql.contains("TABLE_NAME = 'orders'") else { return .rows(columnNames, []) }
            return .rows(columnNames, [
                ["id", "bigint", "bigint unsigned", "NO", nil, "PRI", "auto_increment", ""],
                ["status", "enum", "enum('new','it''s (ok)','back\\\\slash')", "NO", "new", "", "", "Where it is"],
                ["created", "timestamp", "timestamp(3)", "YES", "CURRENT_TIMESTAMP(3)", "", "DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)", ""],
                ["total", "decimal", "decimal(10,2)", "YES", nil, "", "", ""],
                ["taxed", "decimal", "decimal(12,2)", "YES", nil, "", "VIRTUAL GENERATED", ""],
                ["data", "json", "json", "YES", nil, "", "", ""],
                ["bits", "bit", "bit(8)", "YES", "b'0'", "", "", ""],
                ["customer", "int", "int(11)", "NO", nil, "MUL", "", ""],
            ])
        }
        if sql.contains("information_schema.STATISTICS") {
            return .rows(columns("TABLE_CATALOG", "NON_UNIQUE", "INDEX_NAME", "SEQ_IN_INDEX", "COLUMN_NAME", "SUB_PART", "INDEX_TYPE", "EXPRESSION"), [
                ["def", "1", "by_customer", "1", "customer", nil, "BTREE", nil], ["def", "1", "by_customer", "2", "created", nil, "BTREE", nil],
                ["def", "0", "by_total", "1", nil, nil, "BTREE", "(`total` * 2)"], ["def", "0", "PRIMARY", "1", "id", nil, "BTREE", nil],
            ])
        }
        if sql.contains("KEY_COLUMN_USAGE") {
            return .rows(columns("CONSTRAINT_NAME", "COLUMN_NAME", "S", "REFERENCED_TABLE_NAME", "REFERENCED_COLUMN_NAME", "UPDATE_RULE", "DELETE_RULE"), [
                ["fk_customer", "customer", nil, "customers", "id", "NO ACTION", "CASCADE"], ["fk_region", "zone", "geo", "regions", "zone", "RESTRICT", "SET NULL"],
                ["fk_region", "area", "geo", "regions", "area", "RESTRICT", "SET NULL"],
            ])
        }
        if sql == "SHOW CREATE TABLE `orders`" { return .rows(columns("Table", "Create Table"), [["orders", "CREATE TABLE `orders` (...)"]]) }
        return nil
    }

    @Test func structure() async throws {
        let server = try await FakeServer(respond: Self.catalog)
        let structure = try await connect(server).describe(ObjectRef(name: "orders"))
        #expect(structure.columns == [
            ColumnInfo(name: "id", typeName: "bigint unsigned", kind: .integer, isNullable: false, isPrimaryKey: true, isGenerated: true),
            ColumnInfo(name: "status", typeName: "enum", kind: .enumeration, isNullable: false, defaultValue: "new", enumValues: ["new", "it's (ok)", "back\\slash"], comment: "Where it is"),
            ColumnInfo(name: "created", typeName: "timestamp(3)", kind: .temporal, defaultValue: "CURRENT_TIMESTAMP(3)"),
            ColumnInfo(name: "total", typeName: "decimal(10,2)", kind: .decimal),
            ColumnInfo(name: "taxed", typeName: "decimal(12,2)", kind: .decimal, isGenerated: true),
            ColumnInfo(name: "data", typeName: "json", kind: .json),
            ColumnInfo(name: "bits", typeName: "bit(8)", kind: .other, defaultValue: "b'0'"),
            ColumnInfo(name: "customer", typeName: "int(11)", kind: .integer, isNullable: false),
        ])
        #expect(structure.indexes == [
            IndexInfo(name: "PRIMARY", columns: ["id"], isUnique: true, isPrimary: true, method: "btree"),
            IndexInfo(name: "by_customer", columns: ["customer", "created"], method: "btree"),
            IndexInfo(name: "by_total", columns: ["(`total` * 2)"], isUnique: true, method: "btree"),
        ])
        #expect(structure.foreignKeys == [
            ForeignKeyInfo(name: "fk_customer", columns: ["customer"], target: ObjectRef(name: "customers"), targetColumns: ["id"], onUpdate: "NO ACTION", onDelete: "CASCADE"),
            ForeignKeyInfo(name: "fk_region", columns: ["zone", "area"], target: ObjectRef(schema: "geo", name: "regions"), targetColumns: ["zone", "area"], onUpdate: "RESTRICT", onDelete: "SET NULL"),
        ])
        #expect(structure.ddl == "CREATE TABLE `orders` (...)")
        #expect(structure.identityColumns == ["id"])
    }

    @Test func missingTable() async throws {
        let server = try await FakeServer(respond: Self.catalog)
        guard case .server(let error) = await failure({ try await connect(server).describe(ObjectRef(name: "nope")) }) else { Issue.record("no error"); return }
        #expect(error.code == "1146")
    }

    @Test func ddlNeedsAPrivilege() async throws {
        let server = try await FakeServer { sql, peer in
            sql.hasPrefix("SHOW CREATE") ? .error(1142, "SHOW VIEW command denied", state: "42000") : try await Self.catalog(sql, peer)
        }
        #expect(try await connect(server).describe(ObjectRef(name: "orders", kind: .view)).ddl == nil)
        #expect(server.statements.last == "SHOW CREATE VIEW `orders`")
    }

    /// MariaDB writes defaults as SQL.
    @Test(arguments: [("NULL", nil), ("'a''b'", "a'b"), ("''", ""), ("current_timestamp()", "current_timestamp()"), ("5", "5")] as [(String, String?)])
    func mariaDBDefaults(expression: String, value: String?) async throws {
        let server = try await FakeServer(.init(version: "11.4.2-MariaDB")) { sql, _ in
            sql.contains("information_schema.COLUMNS") ? .rows(Self.columnNames, [["c", "varchar", "varchar(9)", "YES", .text(expression), "", "", ""]]) : nil
        }
        #expect(try await connect(server).describe(ObjectRef(name: "t")).columns.first?.defaultValue == value)
    }

    @Test func browsesWithTypedFilters() async throws {
        let server = try await FakeServer(respond: Self.catalog)
        let session = try await connect(server)
        let filter = RowFilter.conditions([FilterCondition(column: "id", op: .greaterThan, value: "5"), FilterCondition(column: "status", value: "new")], matchAll: true)
        let request = BrowseRequest(object: ObjectRef(name: "orders"), filter: filter, sort: [SortOrder(column: "total", ascending: false)], offset: 20, limit: 10)
        _ = try await session.browse(request)
        #expect(server.statements.last == "SELECT * FROM `orders` WHERE `id` > 5 AND `status` = 'new' ORDER BY `total` DESC, `id` ASC LIMIT 10 OFFSET 20")
        _ = try await session.browse(request)
        #expect(server.statements.filter { $0.contains("information_schema.COLUMNS") }.count == 1, "the columns are remembered")
        _ = try await session.execute("ALTER TABLE orders ADD x INT", options: ExecuteOptions())
        _ = try await session.browse(request)
        #expect(server.statements.filter { $0.contains("information_schema.COLUMNS") }.count == 2, "until something may have changed them")
    }

    @Test(arguments: [("3", 42, false), ("999999999", 999_999_999, true)]) func countsOrEstimates(estimate: String, value: Int, isEstimate: Bool) async throws {
        let server = try await FakeServer { sql, peer in
            if sql.hasPrefix("SELECT TABLE_ROWS") { return .rows([FakeColumn(name: "TABLE_ROWS", type: 8, length: 21, characterSet: 63, flags: 32)], [[.text(estimate)]]) }
            if sql.hasPrefix("SELECT COUNT(*)") { return .rows([FakeColumn(name: "COUNT(*)", type: 8, length: 21, characterSet: 63)], [["42"]]) }
            return try await Self.catalog(sql, peer)
        }
        let session = try await connect(server)
        #expect(try await session.count(ObjectRef(name: "orders"), filter: .none) == RowCount(value: value, isEstimate: isEstimate))
        #expect(try await session.count(ObjectRef(name: "orders"), filter: .raw("id > 5")) == RowCount(value: 42, isEstimate: false))
        #expect(server.statements.last == "SELECT COUNT(*) FROM `orders` WHERE (id > 5)")
    }
}

@Suite(.timeLimit(.minutes(1))) struct EditingTests {
    private static let object = ObjectRef(name: "t")
    private static let columns = [ColumnInfo(name: "id", typeName: "int", kind: .integer, isNullable: false, isPrimaryKey: true), ColumnInfo(name: "a", typeName: "varchar(9)", kind: .text)]
    private static let changes = ChangeSet(object: object, columns: columns, changes: [
        .insert(values: ["id": .int(3), "a": .text("it's")]), .update(identity: ["id": .int(1)], values: ["a": .null]), .delete(identity: ["id": .int(2)]),
    ])
    private static let statements = ["INSERT INTO `t` (`id`, `a`) VALUES (3, 'it''s')", "UPDATE `t` SET `a` = NULL WHERE `id` = 1", "DELETE FROM `t` WHERE `id` = 2"]

    private static func isChange(_ sql: String) -> Bool { ["INSERT", "UPDATE", "DELETE"].contains { sql.hasPrefix($0) } }

    @Test func runsWhatItShows() async throws {
        let server = try await FakeServer { sql, _ in Self.isChange(sql) ? .ok(affected: 1) : nil }
        let session = try await connect(server)
        #expect(try await session.preview(Self.changes) == Self.statements)
        try await session.apply(Self.changes)
        #expect(server.userStatements == ["START TRANSACTION"] + Self.statements + ["COMMIT"])
        #expect(server.connections[0].login.withLock { $0!.capabilities } & 2 != 0, "CLIENT_FOUND_ROWS: an equal value counts as a match")
    }

    @Test(arguments: [UInt64(0), 2]) func undoesEverythingUnlessOneRowMatches(matched: UInt64) async throws {
        let server = try await FakeServer { sql, _ in Self.isChange(sql) ? .ok(affected: sql.hasPrefix("UPDATE") ? matched : 1) : nil }
        let session = try await connect(server)
        guard case .conflict(let message) = await failure({ try await session.apply(Self.changes) }) else { Issue.record("no conflict"); return }
        #expect(message.contains("Change 2 of 3 matched \(matched) rows"))
        #expect(server.userStatements == ["START TRANSACTION"] + Self.statements.prefix(2) + ["ROLLBACK"])
    }

    @Test func undoesEverythingOnAnError() async throws {
        let server = try await FakeServer { sql, _ in sql.hasPrefix("UPDATE") ? .error(1048, "Column 'a' cannot be null", state: "23000") : Self.isChange(sql) ? .ok(affected: 1) : nil }
        let session = try await connect(server)
        let error = await failure { try await session.apply(Self.changes) }
        #expect(error == .server(ServerError(message: "Column 'a' cannot be null", code: "1048", detail: "Change 2 of 3")))
        #expect(server.userStatements.last == "ROLLBACK")
    }

    /// `ROLLBACK` warns with 1196 when a MyISAM table keeps its changes.
    @Test func saysWhenTheTableKeepsChanges() async throws {
        let server = try await FakeServer { sql, _ in sql == "ROLLBACK" ? .ok(status: 2, warnings: 1) : Self.isChange(sql) ? .ok(affected: sql.hasPrefix("DELETE") ? 0 : 1) : nil }
        let session = try await connect(server)
        guard case .conflict(let message) = await failure({ try await session.apply(Self.changes) }) else { Issue.record("no conflict"); return }
        #expect(message.contains("were kept"))
    }

    /// `START TRANSACTION` would commit the work that the user has open.
    @Test func leavesAnOpenTransactionAlone() async throws {
        let server = try await FakeServer()
        let session = try await connect(server)
        _ = try await session.execute("BEGIN; DELETE FROM u", options: ExecuteOptions())
        guard case .unsupported = await failure({ try await session.apply(Self.changes) }) else { Issue.record("no error"); return }
        #expect(!server.userStatements.contains("START TRANSACTION"))
        #expect(server.connections[0].status & 1 == 1)
    }

    @Test(arguments: ["DELETE FROM `t` WHERE `id` = 2", "COMMIT"]) func lostWhileSaving(sql: String) async throws {
        let server = try await FakeServer { received, _ in
            if received == sql { return .custom { peer in peer.close(); throw TestFailure("dropped") } }
            return Self.isChange(received) ? .ok(affected: 1) : nil
        }
        let session = try await connect(server)
        guard case .outcomeUnknown = await failure({ try await session.apply(Self.changes) }) else { Issue.record("no error"); return }
    }

    @Test func cancelUndoesEverything() async throws {
        let server = try await FakeServer { sql, _ in
            guard sql.hasPrefix("UPDATE") else { return Self.isChange(sql) ? .ok(affected: 1) : nil }
            return .custom { peer in
                try await peer.waitForKill()
                try await peer.answer(.error(1317, "Query execution was interrupted", state: "70100"))
            }
        }
        let session = try await connect(server)
        async let outcome = failure { try await session.apply(Self.changes) }
        while !server.statements.contains(Self.statements[1]) { try await Task.sleep(for: .milliseconds(2)) }
        await session.cancel()
        #expect(await outcome == .cancelled)
        #expect(server.userStatements.last == "ROLLBACK")
        #expect(!server.userStatements.contains("COMMIT"))
    }
}
