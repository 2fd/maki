import DBCore
import DBPostgres
import Foundation
import Testing

@Suite struct SchemaTests {
    @Test func listsDatabasesAndSchemas() async throws {
        let server = try await FakePostgres { FakeCatalog.list($0.contains("pg_database") ? ["app", "sales"] : ["public", "Ventas 2024"]) }
        let session = try await server.connect()
        #expect(try await session.listDatabases() == ["app", "sales"])
        #expect(try await session.listSchemas() == ["public", "Ventas 2024"])
    }

    private static let objects = FakeCatalog.objects([
        ["public", "events", "p", "125000", "9000000", "All events"], ["public", "users", "r", nil, "8192", nil], ["public", "active", "v", nil, nil, nil],
        ["public", "totals", "m", "12", "16384", nil], ["public", "remote", "f", "1000", nil, nil], ["public", "odd", "S", nil, nil, nil],
    ])

    @Test func listsObjects() async throws {
        let server = try await FakePostgres { _ in Self.objects }
        let listed = try await server.connect().listObjects(schema: "it's")
        #expect(listed.map(\.ref.name) == ["events", "users", "active", "totals", "remote"])
        #expect(listed.map(\.ref.kind) == [.table, .table, .view, .materializedView, .foreignTable])
        #expect(listed.first == ObjectInfo(ref: ObjectRef(schema: "public", name: "events", kind: .table), estimatedRows: 125_000, sizeBytes: 9_000_000, comment: "All events"))
        #expect(listed[1].estimatedRows == nil)
        #expect(server.statements.contains { $0.contains("n.nspname = 'it''s'") && $0.contains("pg_total_relation_size") })
        #expect(server.statements.last == "COMMIT")
    }

    /// Sizes wait for whoever locks a table. The server gives up on them and the list comes anyway.
    @Test func listsObjectsWithoutSizesWhenATableIsLocked() async throws {
        let server = try await FakePostgres {
            $0.contains("pg_total_relation_size") ? .error(code: "57014", message: "canceling statement due to statement timeout") : Self.objects
        }
        let session = try await server.connect()
        #expect(try await session.listObjects(schema: nil).count == 5)
        #expect(await session.isAlive)
        #expect(server.statements.contains("ROLLBACK"))
    }

    // MARK: Structure

    private static func ordersCatalog(_ text: String) -> Reply {
        if text.contains("c.relpersistence") { return FakeCatalog.relation(oid: 700, kind: "r", options: "fillfactor=70", comment: "It's orders") }
        if text.contains("pg_catalog.pg_enum") { return FakeCatalog.table([["20001", "new"], ["20001", "paid"]]) }
        if text.contains("pg_catalog.pg_type t WHERE") { return FakeCatalog.table([["20001", "status", "e", "E", "0"]]) }
        if text.contains("a.attrelid IN") { return FakeCatalog.table([["800", "1", "id"], ["800", "2", "region"]]) }
        if text.contains("pg_catalog.pg_get_indexdef('702', 1, true)") { return FakeCatalog.table([["lower(note)"]]) }
        if text.contains("pg_catalog.pg_attribute a JOIN") {
            return FakeCatalog.columns([
                .init(number: 1, name: "id", type: "bigint", oid: OID.int8, isNotNull: true, identity: "a"),
                .init(number: 2, name: "customer", type: "integer", oid: OID.int4, isNotNull: true, comment: "Who pays"),
                .init(number: 4, name: "region", type: "character varying(2)", oid: OID.varchar, value: "'eu'::character varying", collation: "pg_catalog.\"C\""),
                .init(number: 5, name: "Status", type: "status", oid: 20001, isNotNull: true, value: "'new'::status"),
                .init(number: 6, name: "total", type: "numeric(10,2)", oid: OID.numeric, value: "((price * qty))", generated: "s"),
                .init(number: 7, name: "serial_no", type: "integer", oid: OID.int4, isNotNull: true, value: "nextval('orders_serial_no_seq'::regclass)"),
                .init(number: 8, name: "note", type: "nonempty", oid: OID.text, isDomainNotNull: true),
            ])
        }
        if text.contains("pg_catalog.pg_constraint con") {
            return FakeCatalog.constraints([
                ["orders_customer_fkey", "f", "{2,4}", "800", "crm", "customers", "{1,2}", "a", "c",
                 "FOREIGN KEY (customer, region) REFERENCES crm.customers(id, region) ON DELETE CASCADE", "801"],
                ["orders_pkey", "p", "{1}", "0", nil, nil, nil, " ", " ", "PRIMARY KEY (id)", "701"],
                ["orders_total_check", "c", "{6}", "0", nil, nil, nil, " ", " ", "CHECK ((total >= (0)::numeric))", "0"],
            ])
        }
        if text.contains("pg_catalog.pg_index i") {
            return FakeCatalog.indexes([
                ["702", "orders_note_idx", "f", "f", "btree", nil, "0 2", "2", "CREATE INDEX orders_note_idx ON public.orders USING btree (lower(note), customer)"],
                ["701", "orders_pkey", "t", "t", "btree", nil, "1", "1", "CREATE UNIQUE INDEX orders_pkey ON public.orders USING btree (id)"],
                ["703", "orders_serial_idx", "t", "f", "btree", "(total > (0)::numeric)", "7 4", "1",
                 "CREATE UNIQUE INDEX orders_serial_idx ON public.orders USING btree (serial_no) INCLUDE (region) WHERE (total > (0)::numeric)"],
            ])
        }
        return .error(code: "42601", message: "unexpected query: \(text)")
    }

    @Test func describesATable() async throws {
        let server = try await FakePostgres(answer: Self.ordersCatalog)
        for purpose in [SessionPurpose.interactive(readOnly: false), .interactive(readOnly: true)] {
            let structure = try await server.connect(purpose).describe(ObjectRef(schema: "public", name: "orders"))
            #expect(structure.columns.map(\.name) == ["id", "customer", "region", "Status", "total", "serial_no", "note"])
            #expect(structure.columns.map(\.isPrimaryKey) == [true, false, false, false, false, false, false])
            #expect(structure.columns.map(\.isGenerated) == [true, false, false, false, true, true, false])
            #expect(structure.columns.map(\.isNullable) == [false, false, true, false, true, false, false])
            #expect(structure.columns[3].kind == .enumeration)
            #expect(structure.columns[3].enumValues == ["new", "paid"])
            #expect(structure.columns[1].comment == "Who pays")
            #expect(structure.identityColumns == ["id"])
            #expect(structure.indexes == [
                IndexInfo(name: "orders_note_idx", columns: ["lower(note)", "customer"], method: "btree"),
                IndexInfo(name: "orders_pkey", columns: ["id"], isUnique: true, isPrimary: true, method: "btree"),
                IndexInfo(name: "orders_serial_idx", columns: ["serial_no"], isUnique: true, method: "btree", predicate: "(total > (0)::numeric)"),
            ])
            #expect(structure.foreignKeys == [
                ForeignKeyInfo(name: "orders_customer_fkey", columns: ["customer", "region"], target: ObjectRef(schema: "crm", name: "customers"),
                               targetColumns: ["id", "region"], onUpdate: "NO ACTION", onDelete: "CASCADE"),
            ])
            #expect(structure.ddl == """
                CREATE TABLE "public"."orders" (
                    "id" bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
                    "customer" integer NOT NULL,
                    "region" character varying(2) COLLATE pg_catalog."C" DEFAULT 'eu'::character varying,
                    "Status" status DEFAULT 'new'::status NOT NULL,
                    "total" numeric(10,2) GENERATED ALWAYS AS (((price * qty))) STORED,
                    "serial_no" integer DEFAULT nextval('orders_serial_no_seq'::regclass) NOT NULL,
                    "note" nonempty,
                    CONSTRAINT "orders_pkey" PRIMARY KEY (id),
                    CONSTRAINT "orders_total_check" CHECK ((total >= (0)::numeric)),
                    CONSTRAINT "orders_customer_fkey" FOREIGN KEY (customer, region) REFERENCES crm.customers(id, region) ON DELETE CASCADE
                )
                WITH (fillfactor=70);

                CREATE INDEX orders_note_idx ON public.orders USING btree (lower(note), customer);

                CREATE UNIQUE INDEX orders_serial_idx ON public.orders USING btree (serial_no) INCLUDE (region) WHERE (total > (0)::numeric);

                COMMENT ON TABLE "public"."orders" IS 'It''s orders';

                COMMENT ON COLUMN "public"."orders"."customer" IS 'Who pays';
                """)
        }
    }

    /// The server refuses to attach a table with an identity of its own from version 17 on, where it comes from the parent.
    @Test(arguments: [("17.2", ""), ("16.2", " GENERATED ALWAYS AS IDENTITY")]) func describesAPartitionWithAnIdentity(version: String, clause: String) async throws {
        var settings = FakePostgres.Settings()
        settings.parameters["server_version"] = version
        let server = try await FakePostgres(settings) { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 9, kind: "r", bound: "FOR VALUES FROM (1) TO (2)", parents: "public.events")
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "id", type: "bigint", oid: OID.int8, isNotNull: true, identity: "a")])
                : text.contains("pg_index i") ? FakeCatalog.indexes([]) : FakeCatalog.constraints([])
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "events_1"))
        #expect(structure.ddl == """
            CREATE TABLE "public"."events_1" (
                "id" bigint\(clause) NOT NULL
            );

            ALTER TABLE ONLY public.events ATTACH PARTITION "public"."events_1" FOR VALUES FROM (1) TO (2);
            """)
        #expect(structure.columns.map(\.isGenerated) == [true])
    }

    /// The catalog has one more key for each partition of the target. They would become real constraints to single partitions.
    @Test func listsAForeignKeyToAPartitionedTableOnce() async throws {
        let keys = ["customers", "customers_1", "customers_2"].enumerated().map { number, target in
            ["o_customer_fkey\(number == 0 ? "" : "\(number)")", "f", "{1}", "\(800 + number)", "public", target, "{1}", "a", "a", "FOREIGN KEY (customer) REFERENCES \(target)(id)", "801"]
        }
        let server = try await FakePostgres { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 700, kind: "r")
                : text.contains("a.attrelid IN") ? FakeCatalog.table(["800", "801", "802"].map { [$0, "1", "id"] })
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "customer", type: "bigint", oid: OID.int8)])
                : text.contains("pg_index i") ? FakeCatalog.indexes([])
                : FakeCatalog.constraints(text.contains("up.oid = con.conparentid AND up.conrelid = con.conrelid") ? Array(keys.prefix(1)) : keys)
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "o"))
        #expect(structure.foreignKeys.map(\.target.name) == ["customers"])
        #expect(structure.ddl?.components(separatedBy: "FOREIGN KEY").count == 2)
    }

    /// The column that tells the copies apart does not exist there.
    @Test(arguments: [("PostgreSQL 10.23 on x86_64-pc-linux-gnu", "10.23"), ("CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, go1.19.10)", "13.0.0")])
    func doesNotAskOtherServersForParentConstraints(banner: String, version: String) async throws {
        var settings = FakePostgres.Settings()
        settings.banner = banner
        settings.parameters["server_version"] = version
        let server = try await FakePostgres(settings) { text in
            text.hasPrefix("SHOW CREATE") ? FakeCatalog.table([["orders", "CREATE TABLE …"]])
                : text.contains("obj_description(c.oid, 'pg_class')") ? FakeCatalog.relation(oid: 700, kind: "r") : Self.ordersCatalog(text)
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "orders"))
        #expect(structure.foreignKeys.map(\.name) == ["orders_customer_fkey"])
        #expect(!server.statements.contains { $0.contains("conparentid") })
    }

    @Test func describesAPartition() async throws {
        let server = try await FakePostgres { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 9, kind: "p", partitionKey: "LIST (region)", bound: "FOR VALUES FROM (1) TO (2)", parents: "public.events")
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "region", type: "text", oid: OID.text)])
                : text.contains("pg_index i") ? FakeCatalog.indexes([]) : FakeCatalog.constraints([])
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "events_1"))
        #expect(structure.ddl == """
            CREATE TABLE "public"."events_1" (
                "region" text
            )
            PARTITION BY LIST (region);

            ALTER TABLE ONLY public.events ATTACH PARTITION "public"."events_1" FOR VALUES FROM (1) TO (2);
            """)
        #expect(structure.identityColumns.isEmpty)
    }

    @Test(arguments: [("v", "CREATE VIEW \"public\".\"x\" WITH (security_barrier=true) AS\n SELECT 1 AS n;", ObjectKind.view),
                      ("m", "CREATE MATERIALIZED VIEW \"public\".\"x\" WITH (security_barrier=true) AS\n SELECT 1 AS n;", .materializedView)])
    func describesAView(code: String, ddl: String, kind: ObjectKind) async throws {
        let server = try await FakePostgres { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 9, kind: code, options: "security_barrier=true")
                : text.contains("pg_get_viewdef") ? FakeCatalog.list([" SELECT 1 AS n;"])
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "n", type: "integer", oid: OID.int4)])
                : text.contains("pg_index i") ? FakeCatalog.indexes([]) : FakeCatalog.constraints([])
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "x"))
        #expect(structure.ddl == ddl)
        #expect(structure.ref.kind == kind)
        #expect(structure.columns.map(\.name) == ["n"])
    }

    @Test func describesAForeignTable() async throws {
        let server = try await FakePostgres { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 9, kind: "f")
                : text.contains("pg_foreign_table") ? FakeCatalog.table([["files", "filename", "/srv/it's.csv"], ["files", "format", "csv"]])
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "n", type: "integer", oid: OID.int4)])
                : text.contains("pg_index i") ? FakeCatalog.indexes([]) : FakeCatalog.constraints([])
        }
        let ddl = try await server.connect().describe(ObjectRef(schema: "public", name: "x")).ddl
        #expect(ddl == "CREATE FOREIGN TABLE \"public\".\"x\" (\n    \"n\" integer\n)\nSERVER \"files\"\nOPTIONS (\"filename\" '/srv/it''s.csv', \"format\" 'csv');")
    }

    /// Without them, the new table asks the remote server for other columns. The grammar wants them before the collation.
    @Test func describesTheOptionsOfForeignColumns() async throws {
        let server = try await FakePostgres { text in
            text.contains("c.relpersistence") ? FakeCatalog.relation(oid: 9, kind: "f")
                : text.contains("pg_foreign_table") ? FakeCatalog.table([["files", "table_name", "films"]])
                : text.contains("a.attfdwoptions") ? FakeCatalog.table([["1", "column_name", "film's code"], ["3", "column_name", "year"], ["3", "format", "yyyy"]])
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([
                    .init(number: 1, name: "code", type: "character(5)", oid: OID.text, isNotNull: true, collation: "pg_catalog.\"C\""),
                    .init(number: 2, name: "title", type: "text", oid: OID.text), .init(number: 3, name: "Year", type: "integer", oid: OID.int4),
                ])
                : text.contains("pg_index i") ? FakeCatalog.indexes([]) : FakeCatalog.constraints([])
        }
        let ddl = try await server.connect().describe(ObjectRef(schema: "public", name: "films")).ddl
        #expect(ddl == """
            CREATE FOREIGN TABLE "public"."films" (
                "code" character(5) OPTIONS ("column_name" 'film''s code') COLLATE pg_catalog."C" NOT NULL,
                "title" text,
                "Year" integer OPTIONS ("column_name" 'year', "format" 'yyyy')
            )
            SERVER "files"
            OPTIONS ("table_name" 'films');
            """)
    }

    @Test func reportsAMissingObject() async throws {
        let server = try await FakePostgres { _ in FakeCatalog.objects([]) }
        #expect(await dbError { try await server.connect().describe(ObjectRef(schema: "public", name: "nope")) } == .unsupported("“public.nope” does not exist."))
    }

    /// The hidden `rowid` is the primary key there, and `SELECT *` does not return it.
    @Test func doesNotIdentifyRowsByAHiddenColumn() async throws {
        var settings = FakePostgres.Settings()
        settings.banner = "CockroachDB CCL v23.1.11 (x86_64-pc-linux-gnu, built 2023/09/27 01:53:43, go1.19.10)"
        let server = try await FakePostgres(settings) { text in
            text.hasPrefix("SHOW CREATE") ? FakeCatalog.table([["x", "CREATE TABLE public.x (n INT8 NULL)"]])
                : text.contains("obj_description(c.oid, 'pg_class')") ? FakeCatalog.relation(oid: 9, kind: "r")
                : text.contains("pg_attribute a JOIN") ? FakeCatalog.columns([.init(number: 1, name: "n", type: "bigint", oid: OID.int8)])
                : text.contains("pg_index i") ? FakeCatalog.indexes([["10", "x_pkey", "t", "t", "prefix", nil, "2", "1", ""]])
                : FakeCatalog.constraints([["x_pkey", "p", "{2}", "0", nil, nil, nil, " ", " ", "PRIMARY KEY (rowid)", "10"]])
        }
        let structure = try await server.connect().describe(ObjectRef(schema: "public", name: "x"))
        #expect(structure.identityColumns.isEmpty)
        #expect(structure.ddl == "CREATE TABLE public.x (n INT8 NULL)")
        #expect(server.statements.contains { $0.contains("NOT a.attishidden") })
    }
}
