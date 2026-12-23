import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct DataTests {
    static let table = ObjectRef(schema: "public", name: "users")

    /// A table `users (id bigint primary key, name text)` with the given estimate.
    private static func catalog(_ text: String, estimate: String? = nil, otherwise: Reply) -> Reply {
        if text.contains("c.relpersistence") { return FakeCatalog.relation(oid: 500, kind: "r") }
        if text.contains("pg_catalog.pg_attribute a JOIN") { return FakeCatalog.columns([.init(number: 1, name: "id", type: "bigint", oid: OID.int8, isNotNull: true),
                                                                                       .init(number: 2, name: "name", type: "text", oid: OID.text)]) }
        if text.contains("pg_catalog.pg_constraint con") { return FakeCatalog.constraints([["users_pkey", "p", "{1}", "0", nil, nil, nil, " ", " ", "PRIMARY KEY (id)", "501"]]) }
        if text.contains("pg_catalog.pg_index i") { return FakeCatalog.indexes([]) }
        if text.contains("c.reltuples") { return FakeCatalog.objects([["public", "users", "r", estimate, nil, nil]]) }
        return otherwise
    }

    /// `loose (n integer not null)`, with the given unique indexes and no primary key.
    private static func looseCatalog(_ text: String, uniqueKeys: [(name: String, column: String)] = [], rows: Int = 0) -> Reply {
        if text.contains("c.relpersistence") { return FakeCatalog.relation(oid: 600, kind: "r") }
        if text.contains("pg_catalog.pg_attribute a JOIN") {
            return FakeCatalog.columns([.init(number: 1, name: "n", type: "integer", oid: OID.int4, isNotNull: true), .init(number: 2, name: "note", type: "text", oid: OID.text)])
        }
        if text.contains("pg_catalog.pg_constraint con") { return FakeCatalog.constraints([]) }
        if text.contains("pg_catalog.pg_index i") {
            return FakeCatalog.indexes(uniqueKeys.map { ["601", $0.name, "t", "f", "btree", nil, $0.column, "1", "CREATE UNIQUE INDEX …"] })
        }
        return .rows([FakeColumn("n", OID.int4)], (0..<rows).map { ["\($0)"] })
    }
    private static let loose = ObjectRef(schema: "public", name: "loose")

    // MARK: Browsing

    /// Without a fixed order, the server starts to scan a large table where the page before stopped.
    @Test func browsesAPage() async throws {
        let server = try await FakePostgres { Self.catalog($0, otherwise: .rows([FakeColumn("id", OID.int8)], [["1"], ["2"]])) }
        let session = try await server.connect()
        let result = try await session.browse(BrowseRequest(object: Self.table, offset: 600, limit: 300))
        #expect(result.rows.count == 2)
        #expect(result.notices.isEmpty)
        #expect(server.statements.last == "SELECT * FROM \"public\".\"users\" ORDER BY \"id\" ASC LIMIT 300 OFFSET 600")
        #expect(!server.statements.contains { $0.contains("synchronize_seqscans") })
    }

    /// Only a unique index over columns that are never null fixes the order.
    @Test func ordersPagesByAUniqueKey() async throws {
        let server = try await FakePostgres { Self.looseCatalog($0, uniqueKeys: [("loose_note_key", "2"), ("loose_n_key", "1")], rows: 2) }
        let session = try await server.connect()
        #expect(try await session.browse(BrowseRequest(object: Self.loose, limit: 2)).notices.isEmpty)
        #expect(server.statements.last == "SELECT * FROM \"public\".\"loose\" ORDER BY \"n\" ASC LIMIT 2")
        _ = try await session.browse(BrowseRequest(object: Self.loose, sort: [SortOrder(column: "note")], limit: 2))
        #expect(server.statements.last == "SELECT * FROM \"public\".\"loose\" ORDER BY \"note\" ASC, \"n\" ASC LIMIT 2")
        _ = try await session.browse(BrowseRequest(object: Self.loose, sort: [SortOrder(column: "n", ascending: false)], limit: 2))
        #expect(server.statements.last == "SELECT * FROM \"public\".\"loose\" ORDER BY \"n\" DESC LIMIT 2")
    }

    @Test(arguments: [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)])
    func startsEveryScanAtTheBeginningWithoutAKey(purpose: SessionPurpose) async throws {
        let server = try await FakePostgres { Self.looseCatalog($0, uniqueKeys: [("loose_note_key", "2")], rows: 2) }
        let session = try await server.connect(purpose)
        for (request, hasNotice) in [(BrowseRequest(object: Self.loose, limit: 2), true), (BrowseRequest(object: Self.loose, offset: 2, limit: 3), true),
                                     (BrowseRequest(object: Self.loose, limit: 3), false)] {
            let marker = server.statements.count
            let page = try await session.browse(request)
            #expect(page.rows == [[.int(0)], [.int(1)]])
            // All the rows are on a single page, so nothing can be missing.
            #expect(page.notices.contains { $0.contains("not guaranteed") } == hasNotice)
            let sent = server.statements(after: marker)
            let setting = try #require(sent.firstIndex(of: "SET LOCAL synchronize_seqscans = off"))
            let query = try #require(sent.firstIndex { $0.contains("SELECT * FROM") })
            #expect(setting < query)
            #expect(!sent[setting..<query].contains { $0 == "COMMIT" || $0 == "ROLLBACK" })
        }
        // A local setting only works if the same message brings the query.
        if !purpose.isReadOnly {
            let message = Bytes.message("Q", Bytes().string("SET LOCAL synchronize_seqscans = off; SELECT * FROM \"public\".\"loose\" LIMIT 3"))
            #expect(server.record.current.received.first?.range(of: message) != nil)
        }
    }

    /// It has no such setting, and an unknown one is an error.
    @Test func doesNotSendTheSettingToOtherServers() async throws {
        var settings = FakePostgres.Settings()
        settings.banner = "CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, built 2023/09/27 01:53:43, go1.19.10)"
        let server = try await FakePostgres(settings) { Self.looseCatalog($0, rows: 2) }
        for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
            let page = try await server.connect(purpose).browse(BrowseRequest(object: Self.loose, limit: 2))
            #expect(page.rows.count == 2)
            #expect(page.notices.count == 1)
        }
        #expect(!server.statements.contains { $0.contains("synchronize_seqscans") })
    }

    /// The rows are worth more than their order. A filter by column cannot do without the types.
    @Test func showsTheRowsWhenTheCatalogDoesNotAnswer() async throws {
        let server = try await FakePostgres { text in
            text.contains("pg_catalog.") ? .error(code: "42501", message: "permission denied") : .rows([FakeColumn("n", OID.int4)], [["1"]])
        }
        let session = try await server.connect()
        let page = try await session.browse(BrowseRequest(object: Self.loose, limit: 1))
        #expect(page.rows == [[.int(1)]])
        #expect(page.notices.count == 1)
        let sorted = BrowseRequest(object: Self.loose, sort: [SortOrder(column: "n")], limit: 1)
        #expect(await dbError { try await session.browse(sorted) }?.serverError?.code == "42501")
    }

    /// Knowing the columns, numbers go as numbers and the primary key breaks ties.
    @Test func filtersAndSortsWithTheTypesOfTheTable() async throws {
        let server = try await FakePostgres { Self.catalog($0, otherwise: .rows([FakeColumn("id", OID.int8)], [])) }
        let session = try await server.connect()
        let filter = RowFilter.conditions([FilterCondition(column: "id", op: .greaterThan, value: "10")], matchAll: true)
        _ = try await session.browse(BrowseRequest(object: Self.table, filter: filter, sort: [SortOrder(column: "name", ascending: false)], limit: 50))
        #expect(server.statements.last == "SELECT * FROM \"public\".\"users\" WHERE \"id\" > 10 ORDER BY \"name\" DESC, \"id\" ASC LIMIT 50")
    }

    /// The user did not write the statement, so a position in it means nothing.
    @Test func reportsAFilterErrorWithoutPosition() async throws {
        let server = try await FakePostgres { Self.catalog($0, otherwise: .error(code: "42703", message: "column \"x\" does not exist", extra: ["P": "30"])) }
        let error = await dbError { try await server.connect().browse(BrowseRequest(object: Self.table, filter: .raw("x = 1"))) }?.serverError
        #expect(error == ServerError(message: "column \"x\" does not exist", code: "42703"))
    }

    @Test func aFailedPageDoesNotAbortTheTransactionOfTheUser() async throws {
        let server = try await FakePostgres { $0.contains("FROM") ? .error(code: "42703", message: "no") : .command("UPDATE 1") }
        let session = try await server.connect()
        _ = try await session.execute("BEGIN; UPDATE t SET n = 1", options: .init())
        #expect(await dbError { try await session.browse(BrowseRequest(object: Self.table)) }?.serverError?.code == "42703")
        #expect(try await session.execute("COMMIT", options: .init()).first?.commandTag == "COMMIT")
    }

    // MARK: Counting

    @Test(arguments: [("25000000", "7", RowCount(value: 25_000_000, isEstimate: true)), ("1000", "1007", RowCount(value: 1007, isEstimate: false)),
                      (nil, "3", RowCount(value: 3, isEstimate: false)), (nil, "1000001", RowCount(value: 1_000_001, isEstimate: true))] as [(String?, String, RowCount)])
    func countsExactlyOnlyWhatIsSmall(estimate: String?, counted: String, expected: RowCount) async throws {
        let server = try await FakePostgres { Self.catalog($0, estimate: estimate, otherwise: .rows([FakeColumn("count", OID.int8)], [[counted]])) }
        let session = try await server.connect()
        #expect(try await session.count(Self.table, filter: .none) == expected)
        #expect(server.statements.contains { $0.contains("COUNT(*)") } == (estimate != "25000000"))
    }

    @Test func countsAFilterExactly() async throws {
        let server = try await FakePostgres { Self.catalog($0, estimate: "25000000", otherwise: .rows([FakeColumn("count", OID.int8)], [["12"]])) }
        let count = try await server.connect().count(Self.table, filter: .raw("id < 13"))
        #expect(count == RowCount(value: 12, isEstimate: false))
        #expect(server.statements.last == "SELECT COUNT(*) FROM \"public\".\"users\" WHERE (id < 13)")
    }

    // MARK: Editing

    private static let changes = ChangeSet(object: table, columns: [
        ColumnInfo(name: "id", typeName: "bigint", kind: .integer, isNullable: false, isPrimaryKey: true), ColumnInfo(name: "name", typeName: "text", kind: .text),
    ], changes: [
        .update(identity: ["id": .int(1)], values: ["name": .text("O'Hara")]), .delete(identity: ["id": .int(2)]), .insert(values: ["id": .int(3), "name": .null]),
    ])
    private static let expected = [
        "UPDATE \"public\".\"users\" SET \"name\" = 'O''Hara' WHERE \"id\" = 1", "DELETE FROM \"public\".\"users\" WHERE \"id\" = 2",
        "INSERT INTO \"public\".\"users\" (\"id\", \"name\") VALUES (3, NULL)",
    ]

    private static func tag(_ text: String, rows: Int = 1) -> Reply {
        .command(text.hasPrefix("INSERT") ? "INSERT 0 \(rows)" : "\(text.prefix(6)) \(rows)")
    }

    @Test func appliesExactlyWhatThePreviewShows() async throws {
        let server = try await FakePostgres { Self.tag($0) }
        let session = try await server.connect()
        #expect(try await session.preview(Self.changes) == Self.expected)
        let marker = server.statements.count
        try await session.apply(Self.changes)
        #expect(server.statements(after: marker) == ["BEGIN"] + Self.expected + ["COMMIT"])
    }

    /// DAT-5
    @Test(arguments: [0, 2]) func undoesEverythingWhenAChangeDoesNotMatchOneRow(rows: Int) async throws {
        let server = try await FakePostgres { Self.tag($0, rows: $0.hasPrefix("DELETE") ? rows : 1) }
        let session = try await server.connect()
        let error = await dbError { try await session.apply(Self.changes) }
        #expect(error == .conflict("Change 2 of 3 matched \(rows) rows instead of one. Nothing was saved."))
        #expect(server.statements.suffix(2) == [Self.expected[1], "ROLLBACK"])
        #expect(await session.isAlive)
    }

    @Test func undoesEverythingWhenTheServerRefusesAChange() async throws {
        let server = try await FakePostgres { $0.hasPrefix("INSERT") ? .error(code: "23505", message: "duplicate key value") : Self.tag($0) }
        let session = try await server.connect()
        #expect(await dbError { try await session.apply(Self.changes) }?.serverError?.code == "23505")
        #expect(server.statements.last == "ROLLBACK")
        try await session.apply(ChangeSet(object: Self.table, columns: Self.changes.columns, changes: [Self.changes.changes[0]]))
        #expect(server.statements.last == "COMMIT")
    }

    @Test func cancellingUndoesEverything() async throws {
        let server = try await FakePostgres { $0.hasPrefix("DELETE") ? .working : Self.tag($0) }
        let session = try await server.connect()
        let saving = Task { try await session.apply(Self.changes) }
        try await server.eventually("the second change runs") { $0.statements.contains(Self.expected[1]) }
        await session.cancel()
        #expect(await dbError { try await saving.value } == .cancelled)
        #expect(server.statements.last == "ROLLBACK")
        #expect(await session.isAlive)
    }

    /// Before the COMMIT, a lost connection means that nothing was saved, and there is nothing to doubt.
    @Test func aConnectionLostBeforeTheCommitSavedNothing() async throws {
        let server = try await FakePostgres { $0.hasPrefix("DELETE") ? .hangUp : Self.tag($0) }
        let session = try await server.connect()
        #expect(await dbError { try await session.apply(Self.changes) }?.isConnection == true)
        #expect(!server.statements.contains("COMMIT"))
        try await session.apply(ChangeSet(object: Self.table, columns: Self.changes.columns, changes: [Self.changes.changes[0]]))
    }

    @Test func doesNotMixWithATransactionOfTheUser() async throws {
        let server = try await FakePostgres { Self.tag($0) }
        let session = try await server.connect()
        _ = try await session.execute("BEGIN", options: .init())
        let marker = server.statements.count
        #expect(await dbError { try await session.apply(Self.changes) }?.isUnsupported == true)
        #expect(server.statements(after: marker).isEmpty)
    }
}
