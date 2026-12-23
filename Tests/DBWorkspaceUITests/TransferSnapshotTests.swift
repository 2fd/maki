import AppKit
import DBCore
import DBDesign
import Foundation
import SwiftUI
import Testing
@testable import DBWorkspaceUI

/// The sheets of dumps and restores, and their results in the window.
extension WindowTests {
    @MainActor @Suite
    struct TransferSnapshotTests {
        private let tables = [FakeTable.users(140), .users(9, name: "orders"), .users(3, name: "order_items"), .users(3, name: "products"), .log(), .view()]
        private let restoredObjects = ["public.categories", "public.customers", "public.order_items", "public.orders", "public.payments", "public.products", "public.refunds", "public.reviews",
                                       "public.shipments", "public.stock_movements", "public.users", "public.warehouses", "public.active_users", "public.monthly_sales"]

        private func fixture(_ environment: ConnectionEnvironment = .local, engine: Engine = .postgres, safeMode: SafeMode = .off, database: String? = "shop") async throws -> Fixture {
            let fixture = try Fixture(FakeServer(tables), engine: engine, safeMode: safeMode, environment: environment, database: database)
            try await fixture.start()
            return fixture
        }

        private func draw(_ name: String, _ width: CGFloat, _ height: CGFloat, _ fixture: Fixture) async throws {
            let sheet = try #require(fixture.workspace.transfers.sheet)
            try await snapshot(name, size: CGSize(width: width, height: height), in: fixture.workspace) { TransferSheet(sheet: sheet, workspace: fixture.workspace) }
        }

        @Test func dumps() async throws {
            let local = try await fixture()
            local.workspace.perform(.dump)
            try await draw("dump", 540, 340, local)
            local.workspace.transfers.closeSheet()
            local.workspace.askForDump(of: [local.ref("orders"), local.ref("order_items")])
            try await draw("dump-tables", 540, 560, local)
            guard case .dump(let draft)? = local.workspace.transfers.sheet else { return #expect(Bool(false), "There is no sheet") }
            (draft.chosen, draft.search, draft.format) = ([], "ord", .sql)
            draft.save()
            try await draw("dump-nothing-chosen", 540, 560, local)

            let missing = try await fixture(.production)
            missing.dumps.set(\.unavailable, [.postgresCustom: "This server is PostgreSQL 17, and there is no pg_dump 17 or later on this Mac. Install it with “brew install postgresql@17”."])
            missing.workspace.perform(.dump)
            try await draw("dump-missing-tool", 540, 440, missing)

            let redis = try await fixture(engine: .redis, database: "0")
            redis.workspace.perform(.dump)
            try await draw("dump-redis", 540, 240, redis)
        }

        @Test func restores() async throws {
            let local = try await fixture()
            local.dumps.set(\.inspection, DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "shop", objects: restoredObjects))
            _ = try await local.openDump(name: "shop-2026-12-22.dump")
            try await draw("restore", 540, 470, local)

            let production = try await fixture(.production, safeMode: .confirmWrites)
            production.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .postgres, source: "PostgreSQL 16.2", database: "shop_staging", objects: Array(restoredObjects.prefix(6)), isDestructive: true, warnings: [
                "Line 1340: CREATE INDEX orders_by_day does not work inside a transaction. If the restore fails, part of it will stay.",
                "Line 912: DELETE FROM public.orders is not usual in a dump.",
            ]))
            let draft = try await production.openDump(name: "before-the-migration.sql")
            draft.typedName = "Shop"
            draft.confirm()
            try await draw("restore-production", 540, 760, production)

            let mongo = try await fixture(.staging, engine: .mongodb)
            mongo.dumps.set(\.inspection, DumpInspection(format: .mongoArchive, engine: .mongodb, source: "MongoDB 7.0.14", database: "shop", objects: ["carts", "events"]))
            try await mongo.openDump(name: "shop.archive").options.replacesExisting = true
            try await draw("restore-mongodb", 540, 420, mongo)

            // As mysqldump writes them, and then with a lot to say.
            let mysql = try await fixture(.staging, engine: .mysql)
            var file = DumpInspection(format: .sql, engine: .mysql, source: "MySQL 8.4.3", database: "shop", objects: ["orders", "order_items", "users"], isDestructive: true,
                                      replacement: "Drops and creates again 3 tables. If the database has a table named active_orders, a view takes its place.")
            mysql.dumps.set(\.inspection, file)
            _ = try await mysql.openDump(name: "shop.sql")
            try await draw("restore-mysql", 540, 500, mysql)
            mysql.workspace.transfers.closeSheet()
            let rows = "The file has rows for orders and users but does not create them. They are added to the ones that the tables already have, and their triggers run."
            mysql.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql, source: "MySQL 8.4.3", database: "shop", objects: ["orders", "users"], warnings: [rows], addsRows: true))
            _ = try await mysql.openDump(name: "rows.sql")
            try await draw("restore-only-rows", 540, 480, mysql)
            mysql.workspace.transfers.closeSheet()
            file.warnings = ["max_execution_time", "optimizer_switch", "sort_buffer_size", "join_buffer_size", "wait_timeout", "lock_wait_timeout"].enumerated().map { "Line \($0 + 3): SET \($1) is not usual in a dump." }
                + ["Line 15: CREATE USER support changes the users of the server.", "Line 16: SET max_connections changes the settings of the server."]
            mysql.dumps.set(\.inspection, file)
            _ = try await mysql.openDump(name: "shop.sql")
            try await draw("restore-many-warnings", 540, 620, mysql)
        }

        @Test func restoresThatCannotRun() async throws {
            let missing = try await fixture()
            missing.dumps.set(\.unavailable, [.postgresCustom: "There is no pg_restore 17 or later on this Mac. Install it with “brew install postgresql@17”."])
            _ = try await missing.openDump()
            try await draw("restore-missing-tool", 540, 520, missing)

            // Without it, nobody can say what the archive has.
            let unread = try await fixture(), reason = "pg_restore is not on this Mac, and dumps of PostgreSQL need it. To install it, run “brew install postgresql@17” in Terminal."
            unread.dumps.set(\.unavailable, [.postgresCustom: reason])
            unread.dumps.set(\.failures, [.inspect: .unsupported(reason)])
            _ = try await unread.openDump("PGDMP")
            try await draw("restore-unread", 540, 280, unread)

            let readOnly = try await fixture()
            _ = try await readOnly.openDump()
            var connection = readOnly.workspace.connection
            connection.safeMode = .readOnly
            readOnly.workspace.update(connection)
            try await draw("restore-read-only", 540, 440, readOnly)

            let wrong = try await fixture()
            wrong.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql))
            _ = try await wrong.openDump(name: "invoice\u{202E}lqs.dump")
            try await draw("restore-wrong-server", 540, 220, wrong)

            let reading = try await fixture()
            let gate = reading.dumps.hold(.inspect), url = reading.folder.url.appending(path: "shop.dump")
            try Data("x".utf8).write(to: url)
            reading.files.url = url
            reading.workspace.perform(.restore)
            try await until { reading.workspace.transfers.sheet != nil }
            try await draw("restore-reading", 540, 200, reading)
            gate.open()
        }

        @Test func results() async throws {
            let dumped = try await fixture()
            dumped.dumps.set(\.report, DumpReport(objects: 13, items: 48_210, bytes: 4_200_000, warnings: ["The table “audit.log” was left out: permission denied.", "The large objects of the database were left out."]))
            let dump = try await dumped.dump(to: "shop-2026-12-22.dump")
            try await dump.settled()
            dumped.workspace.transfers.show(dump)
            try await draw("dump-result", 520, 420, dumped)

            dumped.workspace.transfers.closeSheet()
            dumped.dumps.set(\.failures, [.dump: .connection("The connection was lost.")])
            let lost = try await dumped.dump(to: "shop-2026-12-22.dump")
            try await lost.settled()
            dumped.workspace.transfers.show(lost)
            try await draw("dump-failed", 520, 320, dumped)

            let failed = try await fixture(.staging, engine: .mysql)
            failed.dumps.set(\.inspection, DumpInspection(format: .sql, engine: .mysql, objects: restoredObjects))
            failed.dumps.set(\.progress, [DumpProgress(current: "orders", completedObjects: 3, totalObjects: 14, bytes: 1_400_000, totalBytes: 4_200_000)])
            failed.dumps.set(\.failures, [.restore: .server(ServerError(message: "Duplicate entry '7' for key 'orders.PRIMARY'", code: "1062"))])
            let restore = try failed.confirm(try await failed.openDump(name: "shop.sql"))
            try await restore.settled()
            failed.workspace.transfers.show(restore)
            try await draw("restore-failed", 520, 360, failed)
        }

        @Test func history() async throws {
            let fixture = try await fixture()
            try await fixture.dump(to: "shop-2026-12-21.dump").settled()
            fixture.dumps.set(\.report, DumpReport(objects: 13, items: 48_210, bytes: 4_200_000, warnings: ["The table “audit.log” was left out: permission denied."]))
            let dump = try await fixture.dump(to: "shop-2026-12-22.dump")
            try await dump.settled()
            fixture.dumps.set(\.failures, [.restore: .server(ServerError(message: "relation \"orders\" already exists", code: "42P07"))])
            try await fixture.confirm(try await fixture.openDump(name: "yesterday.dump")).settled()
            fixture.workspace.sidebarSection = .history
            fixture.workspace.context.history.load()
            try await until { fixture.workspace.context.history.entries.value?.count == 3 }
            try await snapshot("history-dumps", size: CGSize(width: 260, height: 260), in: fixture.workspace) { SidebarView() }
        }

        /// The bar with one of each kind, in a wide window and in the narrowest one.
        @Test func bar() async throws {
            let fixture = try await fixture(.staging)
            try await fixture.open("users")
            fixture.dumps.set(\.report, DumpReport(objects: 14, items: 48_210, bytes: 4_200_000))
            try await fixture.dump(to: "shop-2026-12-22.dump").settled()
            fixture.dumps.set(\.failures, [.restore: .server(ServerError(message: "relation \"orders\" already exists", code: "42P07"))])
            try await fixture.confirm(try await fixture.openDump(name: "yesterday.dump")).settled()
            fixture.dumps.set(\.failures, [:])
            fixture.dumps.set(\.progress, [DumpProgress(current: "public.order_items", completedObjects: 3, totalObjects: 14, bytes: 1_400_000, totalBytes: 4_200_000)])
            let gate = fixture.dumps.hold(.restore), running = try fixture.confirm(try await fixture.openDump(name: "shop-2026-12-20.dump"))
            try await until { running.progress.bytes > 0 }
            try await snapshot("transfers", size: CGSize(width: 860, height: 420), in: fixture.workspace) { WorkspaceDetail() }
            try await snapshot("transfers-narrow", size: CGSize(width: 420, height: 320), in: fixture.workspace) { WorkspaceDetail() }
            for day in 17...19 { try await fixture.dump(to: "shop-2026-12-\(day).dump").settled() }
            #expect(running.isRunning)
            try await snapshot("transfers-many", size: CGSize(width: 860, height: 420), in: fixture.workspace) { WorkspaceDetail() }
            gate.open()
        }
    }
}
