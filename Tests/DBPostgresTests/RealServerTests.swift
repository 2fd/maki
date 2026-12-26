import DBCore
@testable import DBPostgres
import Foundation
import Testing

/// Runs against the server of `MAKISQL_TEST_POSTGRES_URL`, for example `postgres://user:password@localhost/scratch`. The user must be
/// able to create a schema; everything the tests make is inside one with a unique name, dropped at the end.
@Suite(.serialized, .enabled(if: RealServer.url != nil, "MAKISQL_TEST_POSTGRES_URL is not set"))
struct RealServerTests {
    @Test func connectsAndIdentifiesTheServer() async throws {
        let session = try await RealServer.connect()
        #expect(await session.serverInfo.version != "")
        #expect(try await session.listDatabases().contains(try #require(await session.currentDatabase)))
        try await session.ping()
        await session.close()
    }

    /// `ecpg` checks their grammar, and only a server knows whether the names in them exist.
    @Test func knowsWhatADumpAsks() async throws {
        try await RealServer.withSchema { session, schema in
            _ = try await session.execute("""
                CREATE TABLE \(schema).logs (id int, day date) PARTITION BY RANGE (day);
                CREATE TABLE \(schema).logs_1 PARTITION OF \(schema).logs FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
                CREATE TABLE \(schema).empty (id int);
                CREATE FUNCTION \(schema).touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN new; END $$;
                CREATE TRIGGER touch BEFORE INSERT ON \(schema).empty FOR EACH ROW EXECUTE FUNCTION \(schema).touch();
                CREATE TRIGGER other BEFORE UPDATE ON \(schema).empty FOR EACH ROW EXECUTE FUNCTION \(schema).touch();
                INSERT INTO \(schema).logs VALUES (1, '2026-06-01');
                """, options: .init())
            func rows(_ query: String) async throws -> [ResultRow] { try await session.execute(query, options: .init()).first?.rows ?? [] }
            let queries = CatalogQueries(server: ServerIdentity(banner: "PostgreSQL 17.2 on x", reported: "17.2")), logs = ObjectRef(schema: schema, name: "logs")
            #expect(try await rows(queries.dumpSelection([logs])) == ["logs", "logs_1"].map { [.text(schema), .text($0), .text($0 == "logs" ? "p" : "r"), .null, .bool(false)] })
            #expect(try await rows(CatalogQueries.filled([ObjectRef(schema: schema, name: "empty"), ObjectRef(schema: schema, name: "logs_1")])) == [[.int(1)]])
            #expect(try await rows(CatalogQueries.tableParents).contains([.text(schema), .text("logs_1"), .text(schema), .text("logs"), .bool(false)]))
            #expect(try await rows(CatalogQueries.insertTriggers).filter { $0.first == .text(schema) } == [[.text(schema), .text("empty"), .text("touch"), .bool(false)]])
            #expect(try await rows(CatalogQueries.databaseExtras).count == 1)
            _ = try await rows(CatalogQueries.tablesOfExtensions)
        }
    }

    @Test func rejectsAWrongPassword() async throws {
        let error = await dbError { try await RealServer.connect { $0.password = "wrong-\(UUID().uuidString)" } }
        // A server that trusts every local connection does not ask for it.
        if let error { #expect(error.isAuthentication) }
    }

    @Test func readsTypes() async throws {
        try await RealServer.withSchema { session, schema in
            _ = try await session.execute("""
                CREATE TYPE \(schema).mood AS ENUM ('sad', 'happy'); CREATE DOMAIN \(schema).cents AS bigint CHECK (VALUE >= 0);
                """, options: .init())
            let result = try await session.execute("""
                SELECT true, 42::int2, -9223372036854775808::int8, 1.50::numeric(10,2), 'NaN'::float8, 'ñ👍'::varchar(9), '\\x00ff'::bytea,
                  DATE '2024-02-29', '{"a": 1}'::jsonb, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid, ARRAY[1, NULL, 3]::int4[], NULL::text,
                  'happy'::\(schema).mood, 7::\(schema).cents, ARRAY['sad']::\(schema).mood[]
                """, options: .init()).first
            #expect(result?.rows == [[
                .bool(true), .int(42), .int(.min), .decimal("1.50"), .decimal("NaN"), .text("ñ👍"), .bytes(Data([0, 0xFF])), .temporal("2024-02-29"),
                .json("{\"a\": 1}"), .text("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"), .text("{1,NULL,3}"), .null, .text("happy"), .int(7), .text("{sad}"),
            ]])
            #expect(result?.columns.map(\.kind) == [.boolean, .integer, .integer, .decimal, .decimal, .text, .binary, .temporal, .json, .uuid, .array, .text,
                                                    .enumeration, .integer, .array])
            #expect(result?.columns[3].typeName == "numeric(10,2)")
            #expect(result?.columns[5].typeName == "varchar(9)")
        }
    }

    @Test func browsesEditsAndDescribes() async throws {
        try await RealServer.withSchema { session, schema in
            _ = try await session.execute("""
                CREATE TABLE \(schema).customers (id int, region text, PRIMARY KEY (id, region));
                CREATE TYPE \(schema).status AS ENUM ('new', 'paid');
                CREATE TABLE \(schema).orders (
                  id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, customer int, region text DEFAULT 'eu', status \(schema).status NOT NULL DEFAULT 'new',
                  note text, total numeric(10,2) CHECK (total >= 0),
                  FOREIGN KEY (customer, region) REFERENCES \(schema).customers ON DELETE CASCADE);
                CREATE INDEX orders_note_idx ON \(schema).orders (lower(note), customer) WHERE note IS NOT NULL;
                COMMENT ON COLUMN \(schema).orders.note IS 'It''s free text';
                CREATE VIEW \(schema).paid AS SELECT id FROM \(schema).orders WHERE status = 'paid';
                INSERT INTO \(schema).orders (note, total) SELECT 'note ' || n, n FROM generate_series(1, 25) n;
                """, options: .init())
            let table = ObjectRef(schema: schema, name: "orders")

            let objects = try await session.listObjects(schema: schema)
            #expect(objects.map(\.ref.name) == ["customers", "orders", "paid"])
            #expect(objects.map(\.ref.kind) == [.table, .table, .view])
            #expect(try await session.listSchemas().contains(schema))

            let structure = try await session.describe(table)
            #expect(structure.identityColumns == ["id"])
            #expect(structure.columns.first { $0.name == "status" }?.enumValues == ["new", "paid"])
            #expect(structure.columns.first { $0.name == "note" }?.comment == "It's free text")
            #expect(structure.columns.first?.isGenerated == true)
            #expect(structure.indexes.first { $0.name == "orders_note_idx" }?.columns == ["lower(note)", "customer"])
            #expect(structure.indexes.first { $0.name == "orders_note_idx" }?.predicate == "(note IS NOT NULL)")
            #expect(structure.foreignKeys.first?.targetColumns == ["id", "region"])
            #expect(structure.foreignKeys.first?.onDelete == "CASCADE")
            #expect(try await session.describe(ObjectRef(schema: schema, name: "paid", kind: .view)).ddl?.hasPrefix("CREATE VIEW") == true)

            // The definition must be valid SQL that makes the same table.
            let ddl = try #require(structure.ddl)
            _ = try await session.execute("DROP VIEW \(schema).paid; ALTER TABLE \(schema).orders RENAME TO original; ALTER INDEX \(schema).orders_note_idx RENAME TO original_idx; ALTER INDEX \(schema).orders_pkey RENAME TO original_pkey", options: .init())
            _ = try await session.execute(ddl, options: .init())
            #expect(try await session.describe(table).columns == structure.columns)
            _ = try await session.execute("DROP TABLE \(schema).orders; ALTER TABLE \(schema).original RENAME TO orders", options: .init())

            let filter = RowFilter.conditions([FilterCondition(column: "id", op: .greaterThan, value: "20")], matchAll: true)
            let page = try await session.browse(BrowseRequest(object: table, filter: filter, sort: [SortOrder(column: "total", ascending: false)], offset: 1, limit: 2))
            #expect(page.rows.map(\.first) == [.int(24), .int(23)])
            #expect(try await session.count(table, filter: .none) == RowCount(value: 25, isEstimate: false))
            #expect(try await session.count(table, filter: filter) == RowCount(value: 5, isEstimate: false))

            let changes: [RowChange] = [
                .update(identity: ["id": .int(1)], values: ["note": .text("O'Hara \\ ñ"), "status": .text("paid"), "total": .null]),
                .delete(identity: ["id": .int(2)]), .insert(values: ["id": .int(100), "note": .null]),
            ]
            try await session.apply(ChangeSet(object: table, columns: structure.columns, changes: changes))
            #expect(try await session.browse(BrowseRequest(object: table, filter: .raw("id = 1"))).rows.first?.contains(.text("O'Hara \\ ñ")) == true)

            let conflict = ChangeSet(object: table, columns: structure.columns, changes: [.delete(identity: ["id": .int(3)]), .delete(identity: ["id": .int(9999)])])
            #expect(await dbError { try await session.apply(conflict) }?.isConflict == true)
            #expect(try await session.count(table, filter: .raw("id = 3")).value == 1)
        }
    }

    /// Larger than a quarter of the default `shared_buffers`: from that size on, a scan starts where the one before stopped.
    @Test func pagesThroughALargeTableWithoutAKey() async throws {
        try await RealServer.withSchema { owner, schema in
            _ = try await owner.execute("CREATE TABLE \(schema).loose AS SELECT n FROM generate_series(1, 2000000) n", options: .init())
            for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
                let session = try await RealServer.connect(purpose)
                for offset in [50_000, 50_500, 51_000, 0] {
                    let page = try await session.browse(BrowseRequest(object: ObjectRef(schema: schema, name: "loose"), offset: offset, limit: 500))
                    #expect(page.rows.map(\.first) == (1...500).map { .int(Int64(offset + $0)) })
                    #expect(page.notices.count == 1)
                }
                await session.close()
            }
        }
    }

    @Test func describesPartitionsAndTheKeysToThem() async throws {
        try await RealServer.withSchema { session, schema in
            // Before, a partitioned table had no identity columns.
            guard let major = await session.serverInfo.version.split(separator: ".").first.flatMap({ Int($0) }), major >= 17 else { return }
            _ = try await session.execute("""
                CREATE TABLE \(schema).customers (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY) PARTITION BY RANGE (id);
                CREATE TABLE \(schema).customers_1 PARTITION OF \(schema).customers FOR VALUES FROM (1) TO (100);
                CREATE TABLE \(schema).customers_2 PARTITION OF \(schema).customers FOR VALUES FROM (100) TO (200);
                CREATE TABLE \(schema).orders (customer bigint REFERENCES \(schema).customers);
                """, options: .init())
            #expect(try await session.describe(ObjectRef(schema: schema, name: "orders")).foreignKeys.map(\.target.name) == ["customers"])

            let partition = ObjectRef(schema: schema, name: "customers_1")
            let structure = try await session.describe(partition)
            _ = try await session.execute("ALTER TABLE \(schema).customers DETACH PARTITION \(schema).customers_1; DROP TABLE \(schema).customers_1", options: .init())
            _ = try await session.execute(try #require(structure.ddl), options: .init())
            #expect(try await session.describe(partition).columns == structure.columns)
        }
    }

    @Test func cutsLargeResultsAndCancels() async throws {
        for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
            let session = try await RealServer.connect(purpose)
            let start = ContinuousClock.now
            let result = try await session.execute("SELECT generate_series(1, 200000000)", options: .init(rowLimit: 100)).first
            #expect(result?.rows.count == 100)
            #expect(result?.isTruncated == true)
            #expect(.now - start < .seconds(20))

            let sleeping = Task { try await session.execute("SELECT pg_sleep(60)", options: .init()) }
            try await Task.sleep(for: .milliseconds(300))
            await session.cancel()
            #expect(await dbError { try await sleeping.value } == .cancelled)
            #expect(await dbError { try await session.execute("SELECT pg_sleep(60)", options: .init(timeout: .milliseconds(300))) }?.isTimeout == true)
            #expect(try await session.execute("SELECT 1", options: .init()).first?.rows == [[.int(1)]])
            await session.close()
        }
    }

    @Test func enforcesReadOnly() async throws {
        try await RealServer.withSchema { owner, schema in
            _ = try await owner.execute("""
                CREATE TABLE \(schema).t (n int); INSERT INTO \(schema).t VALUES (1);
                CREATE FUNCTION \(schema).wipe() RETURNS int LANGUAGE sql AS 'DELETE FROM \(schema).t RETURNING n';
                """, options: .init())
            let session = try await RealServer.connect(.agent(readOnly: true))
            #expect(try await session.execute("SELECT n FROM \(schema).t", options: .init(rowLimit: 5)).first?.rows == [[.int(1)]])
            for text in ["DELETE FROM \(schema).t", "SELECT \(schema).wipe()", "DROP TABLE \(schema).t", "WITH d AS (DELETE FROM \(schema).t RETURNING n) SELECT * FROM d"] {
                #expect(await dbError { try await session.execute(text, options: .init()) }?.serverError?.code == "25006")
            }
            #expect(await dbError { try await session.execute("COMMIT; DELETE FROM \(schema).t", options: .init()) } != nil)
            _ = await dbError { try await session.execute("COMMIT", options: .init()) }
            #expect(await dbError { try await session.execute("DELETE FROM \(schema).t", options: .init()) }?.serverError?.code == "25006")
            #expect(try await owner.count(ObjectRef(schema: schema, name: "t"), filter: .none).value == 1)
            await session.close()
        }
    }

    /// TX-1
    @Test func aTransactionThatWrites() async throws {
        try await RealServer.withSchema { owner, schema in
            _ = try await owner.execute("CREATE TABLE \(schema).t (n int PRIMARY KEY); INSERT INTO \(schema).t VALUES (1)", options: .init())
            let session = try await RealServer.connect(.agent(readOnly: false)), atomic = ExecuteOptions(isAtomic: true), table = ObjectRef(schema: schema, name: "t")
            #expect(await dbError { try await session.execute("INSERT INTO \(schema).t VALUES (2); INSERT INTO \(schema).t VALUES (1)", options: atomic) }?.serverError?.code == "23505")
            #expect(try await owner.count(table, filter: .none).value == 1)
            #expect(await dbError { try await session.execute("VACUUM \(schema).t", options: atomic) }?.serverError?.code == "25001")
            #expect(try await session.execute("VACUUM \(schema).t", options: .init()).count == 1)
            guard case .outcomeUnknown = await dbError({ try await session.execute("INSERT INTO \(schema).t VALUES (3); COMMIT; DELETE FROM \(schema).t", options: atomic) }) else { Issue.record("nobody noticed"); return }
            #expect(try await session.execute("INSERT INTO \(schema).t VALUES (4); CREATE TABLE \(schema).u (n int); DELETE FROM \(schema).t WHERE n = 1", options: atomic).map(\.affectedRows) == [1, nil, 1])
            #expect(try await owner.count(table, filter: .none).value == 2)
            await session.close()
        }
    }

    /// It makes roles, so it only does something with a user that can.
    @Test func saysWhatTheUserCanDo() async throws {
        try await RealServer.withSchema { owner, schema in
            let reader = "\(schema)_r", writer = "\(schema)_w", member = "\(schema)_m", password = UUID().uuidString
            guard let superuser = try? await owner.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user", options: .init()).first?.rows, superuser == [[.bool(true)]] else { return }
            #expect(try await owner.userAccess() == .administrator)
            let clean = "DROP OWNED BY \(reader), \(writer), \(member); DROP ROLE \(member); DROP ROLE \(reader); DROP ROLE \(writer)"
            _ = try await owner.execute("""
                CREATE TABLE \(schema).t (id int PRIMARY KEY, name text, note text); CREATE TABLE \(schema).log (id int PRIMARY KEY);
                CREATE ROLE \(reader) LOGIN PASSWORD '\(password)'; CREATE ROLE \(writer) LOGIN PASSWORD '\(password)'; CREATE ROLE \(member) LOGIN NOINHERIT PASSWORD '\(password)';
                GRANT USAGE ON SCHEMA \(schema) TO \(reader), \(writer), \(member); GRANT SELECT ON ALL TABLES IN SCHEMA \(schema) TO \(reader), \(writer), \(member);
                GRANT UPDATE (note) ON \(schema).t TO \(writer); GRANT INSERT ON \(schema).log TO \(writer); GRANT \(writer) TO \(member);
                """, options: .init())
            func check(_ role: String, _ body: (PostgresSession) async throws -> Void) async throws {
                let session = try await RealServer.connect { ($0.username, $0.password) = (role, password) }
                try await body(session)
                await session.close()
            }
            let table = ObjectRef(schema: schema, name: "t"), log = ObjectRef(schema: schema, name: "log")
            do {
                try await check(reader) { session in
                    // Before PostgreSQL 15 everybody can create tables in the schema public.
                    let isOpen = try await session.execute("SELECT has_schema_privilege('public', 'CREATE')", options: .init()).first?.rows == [[.bool(true)]]
                    let access = try await session.userAccess(), privileges = try await session.describe(table).privileges
                    #expect(access == (isOpen ? .readWrite : .readOnly))
                    #expect(privileges == TablePrivileges(canInsert: false, canUpdate: false, canDelete: false))
                }
                try await check(writer) { session in
                    let access = try await session.userAccess(), ofTable = try await session.describe(table).privileges, ofLog = try await session.describe(log).privileges
                    #expect(access == .readWrite)
                    #expect(ofTable == TablePrivileges(canInsert: false, canUpdate: true, canDelete: false, fixedColumns: ["id", "name"]))
                    #expect(ofLog == TablePrivileges(canInsert: true, canUpdate: false, canDelete: false))
                }
                // It only reads until it runs SET ROLE.
                try await check(member) { session in
                    let access = try await session.userAccess()
                    #expect(access != .readOnly)
                }
                #expect(try await owner.describe(table).privileges == TablePrivileges(canInsert: true, canUpdate: true, canDelete: true))
            } catch {
                _ = try? await owner.execute(clean, options: .init())
                throw error
            }
            _ = try await owner.execute(clean, options: .init())
        }
    }

    @Test func reportsErrorsAndRefusesClientCopies() async throws {
        let session = try await RealServer.connect()
        let text = "SELECT 1; SELECT '👍', nope"
        let error = await dbError { try await session.execute(text, options: .init()) }?.serverError
        #expect(error?.code == "42703")
        #expect(error?.position == (text as NSString).range(of: "nope").location)
        #expect(await dbError { try await session.execute("COPY (SELECT 1) TO STDOUT", options: .init()) }?.isUnsupported == true)
        #expect(try await session.execute("DO $$ BEGIN RAISE NOTICE 'hello'; END $$", options: .init()).first?.notices == ["NOTICE: hello"])
        await session.close()
    }
}

enum RealServer {
    static let url = ProcessInfo.processInfo.environment["MAKISQL_TEST_POSTGRES_URL"].flatMap { $0.isEmpty ? nil : $0 }

    static func connect(_ purpose: SessionPurpose = .interactive(readOnly: false), _ change: (inout ConnectionConfig) -> Void = { _ in }) async throws -> PostgresSession {
        guard let url else { throw TestFailure("MAKISQL_TEST_POSTGRES_URL is not set") }
        var config = try ConnectionStringParser.parse(url).config
        change(&config)
        return try await PostgresSession.connect(config: config, purpose: purpose, endpoint: try #require(config.primaryHost), tlsServerName: config.primaryHost?.host ?? "",
                                                 connectTimeout: .seconds(15))
    }

    /// The name is lowercase, so it needs no quotes.
    static func withSchema(_ body: (PostgresSession, String) async throws -> Void) async throws {
        let session = try await connect()
        let schema = "database_app_test_" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(16)
        _ = try await session.execute("CREATE SCHEMA \(schema)", options: .init())
        do {
            try await body(session, schema)
        } catch {
            _ = try? await session.execute("DROP SCHEMA \(schema) CASCADE", options: .init())
            throw error
        }
        _ = try await session.execute("DROP SCHEMA \(schema) CASCADE", options: .init())
        await session.close()
    }
}
