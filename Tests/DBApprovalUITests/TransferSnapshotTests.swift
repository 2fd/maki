import DBCore
import DBDesign
import DBStore
import Foundation
import SwiftUI
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// Draws the panel, the activity and the settings of dumps and restores to PNG files that a person can look at.
extension WindowTests {
    @MainActor @Suite
    struct TransferSnapshotTests {
        private let partial = "/Users/ada/dev/shop-api/shop.dump.partial"
        private let production = makeConnection("Shop production", environment: .production, alias: "shop-prod")
        private let writable = makeConnection("Shop staging", environment: .staging, access: .readWrite, alias: "shop-staging")
        private let tables = ["public.orders", "public.order_items", "public.customers", "public.addresses", "public.payments", "public.refunds", "public.products", "public.product_images", "audit.events", "audit.sessions"]

        private func model(_ request: ApprovalRequest) -> ApprovalModel {
            let model = ApprovalModel(request, authenticator: FakeDevice().authenticator(), time: .system, completion: { _ in })
            model.flow.frontChanged(true)
            model.visibilityChanged(true)
            return model
        }

        private func panel(_ name: String, _ request: ApprovalRequest, height: CGFloat = 875) async throws {
            let model = model(request), view = ApprovalView(model, availableHeight: height)
            try await eventually("the sensor is on") { model.flow.phase == .sensing }
            let size = fittingSize(of: view)
            #expect(size.width == ApprovalView.width && size.height <= height, "\(name) is \(size)")
            try await snapshot("approval-\(name)", size: size) { view }
        }

        @Test func dumps() async throws {
            try await panel("dump", makeRequest(.dump(DumpRequest(format: .postgresCustom), path: partial), on: production, reason: "A copy to try the new migration on my machine."))
            let some = DumpRequest(format: .sql, objects: tables.map { let parts = $0.split(separator: "."); return ObjectRef(schema: String(parts[0]), name: String(parts[1])) }, content: .structureOnly)
            try await panel("dump-objects", makeRequest(.dump(some, path: "/Users/ada/dev/a-company-with-a-long-name/services/shop-api/tests/fixtures/schema.sql.partial"), on: writable, database: "shop_archive"))
        }

        @Test func restores() async throws {
            let inspection = DumpInspection(format: .postgresCustom, engine: .postgres, source: "PostgreSQL 17.5", database: "shop", objects: tables + (1...32).map { "reports.week_\($0)" })
            try await panel("restore", makeRequest(makeRestore("/Users/ada/Downloads/shop.dump", inspection), on: writable, reason: "Load yesterday’s copy to reproduce the bug."))
            let hostile = DumpInspection(format: .sql, source: "Postgre\u{202E}SQL", objects: ["public.orders", "public.\u{200B}users"], isDestructive: true,
                                         warnings: ["Creates the extension “dblink”, which can connect to other servers.", "Creates the role “ada\u{202E}nimda”.", "One statement can’t run in a transaction, so a failure leaves a part: CREATE INDEX CONCURRENTLY."])
            var target = writable
            (target.name, target.alias, target.environment) = ("Shop production", "shop-prod", .production)
            try await panel("restore-production", makeRequest(makeRestore("/Users/ada/Downloads/shop\u{202E}pmud.sql", hostile, options: RestoreOptions(replacesExisting: true, skipsOwnership: false)), on: target))
            try await panel("restore-small-screen", makeRequest(makeRestore("/Users/ada/Downloads/shop.dump", inspection, options: RestoreOptions(replacesExisting: true)), on: target, reason: "Load yesterday’s copy to reproduce the bug."), height: 690)
            let rows = DumpInspection(format: .sql, engine: .mysql, source: "MySQL 8.4.2", database: "shop", objects: ["orders", "customers", "events"], isDestructive: true, warnings: [
                "Line 40: DROP TABLE audit deletes it, and the file does not create it again.",
                "The file has rows for events but does not create it. They are added to the ones that the table already has, and its triggers run.",
            ], addsRows: true, replacement: "Drops and creates again 2 tables. If the database has a table named active_orders, a view takes its place.")
            let mysql = makeConnection("Shop staging", engine: .mysql, environment: .staging, access: .readWrite, alias: "shop-staging")
            try await panel("restore-adds-rows", makeRequest(makeRestore("/Users/ada/Downloads/shop.sql", rows), on: mysql))
            try await panel("restore-redis", makeRequest(makeRestore("/Users/ada/cache.redisdump", size: 912_000, DumpInspection(format: .redisKeys, engine: .redis, source: "Redis 7.4", database: "0", items: 5_210)),
                                                         on: makeConnection("Sessions", engine: .redis, database: "0", access: .readWrite, alias: "sessions")))
        }

        /// The worst case of each part at once, also on a small screen.
        @Test func everythingIsLong() async throws {
            let inspection = DumpInspection(format: .sql, source: String(repeating: "A long name of a server ", count: 12), database: String(repeating: "database_", count: 20),
                                            objects: (1...1_000).map { "public.\(String(repeating: "a_table_with_a_long_name_", count: 8))\($0)" }, isDestructive: true,
                                            warnings: (1...50).map { "Statement \($0) isn’t usual in a dump: " + String(repeating: "SELECT something_long(); ", count: 8) })
            let target = makeConnection("Analytics warehouse for the European subsidiary, replicated every night", database: "warehouse", environment: .production, access: .readWrite,
                                        alias: "analytics-warehouse-for-the-european-subsidiary-replicated-every")
            let peer = makePeer([AppIdentity.cliName, "claude wants to dump Shop staging " + String(repeating: "⸻", count: 56), "node", "zsh", "Visual Studio Code"])
            let request = makeRequest(makeRestore("/Users/ada/" + String(repeating: "a long folder/", count: 60) + "shop.sql", inspection, options: RestoreOptions(replacesExisting: true)),
                                      on: target, database: "archive", peer: peer, reason: String(repeating: "The reason goes on and on, as far as it is allowed to. ", count: 9))
            try await panel("restore-long", request)
            try await panel("restore-long-small-screen", request, height: 690)
        }

        @Test func theWholePathAndHash() async throws {
            let path = "/Users/ada/" + String(repeating: "a long folder/", count: 12) + "shop.sql"
            let content = TransferContent(restore: RestoreSource(path: path, size: 912_000, contents: .init(sha256: sampleHash, inspection: DumpInspection(format: .sql, objects: ["public.orders"]))),
                                          options: RestoreOptions(), engine: .postgres)
            for isWhole in [false, true] {
                let card = TransferCard(content: content, showsEverything: isWhole).frame(width: 548)
                try await snapshot("transfer-card\(isWhole ? "-whole" : "")", size: fittingSize(of: card)) { card }
            }
        }

        // MARK: What cannot be hidden

        private func picture(of request: ApprovalRequest) async -> Data {
            await SnapshotRenderer.png(of: ApprovalView(model(request), availableHeight: 875), size: CGSize(width: ApprovalView.width, height: 480), dark: false, after: .milliseconds(150))
        }

        @Test func theRequesterCannotPushTheConnectionAway() async throws {
            let now = Date()
            for name in ["claude wants to dump Shop staging " + String(repeating: "⸻", count: 56), String(repeating: "W", count: 100)] {
                func request(_ connection: String) -> ApprovalRequest {
                    makeRequest(.dump(DumpRequest(format: .sql), path: partial), on: makeConnection(connection), peer: makePeer([AppIdentity.cliName, name]), now: now)
                }
                let real = await picture(of: request("Shop production")), same = await picture(of: request("Shop production")), other = await picture(of: request("Shop staging"))
                #expect(real == same && real != other)
            }
        }

        // MARK: Activity

        @Test func activity() async throws {
            let folder = try TemporaryFolder(), history = HistoryStore(url: folder.url.appending(path: "history.sqlite"))
            let shop = makeConnection("Shop production", environment: .production, access: .readWrite), cache = makeConnection("Events", engine: .mongodb, access: .readWrite), now = Date()
            func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
            func done(_ path: String, _ warnings: [String] = []) -> AgentTransfer { AgentTransfer(path: path, format: .postgresCustom, bytes: 48_300_000, objects: 42, items: 3_410_220, warnings: warnings) }
            let orders = DumpRequest(format: .sql, objects: [ObjectRef(schema: "public", name: "orders"), ObjectRef(schema: "public", name: "customers")], content: .structureOnly)
            let archive = DumpInspection(format: .mongoArchive, engine: .mongodb, source: "MongoDB 8.0", objects: ["events"])
            let sink = StoreAuditSink(history: history, connections: StubDirectory(connections: [shop, cache]))
            for var record in [
                makeRecord(.query(statement: "SELECT count(*) FROM orders"), on: shop, outcome: .succeeded(rows: 1), date: ago(95)),
                makeRecord(.restore(RestoreSource(path: "/Users/ada/notes.txt", size: 1_200), options: RestoreOptions()), on: shop, outcome: .blocked(reasons: ["The file is not a dump that Maki can read."]), date: ago(80), duration: nil),
                makeRecord(.dump(orders, path: "/Users/ada/dev/schema.sql.partial"), on: shop, outcome: .denied(.deniedByUser), date: ago(62), duration: nil),
                makeRecord(.dump(DumpRequest(format: .postgresCustom), path: partial), on: shop, outcome: .succeeded(rows: 3_410_220), date: ago(40), duration: 74, transfer: done(partial)),
                makeRecord(.dump(DumpRequest(format: .sql), path: "/Users/ada/dev/shop.sql.partial"), on: shop, outcome: .succeeded(rows: 3_410_220), date: ago(30), duration: 74,
                           transfer: done("/Users/ada/dev/shop.sql.partial", ["The table “audit.events” was left out, because the user can’t read it.", "The function “recalc” was left out, because its owner is another user."])),
                makeRecord(makeRestore("/Users/ada/Downloads/shop.dump", options: RestoreOptions(replacesExisting: true)), on: shop, outcome: .succeeded(rows: nil), reason: "Load yesterday’s copy.", date: ago(20), duration: 131, transfer: done("/Users/ada/Downloads/shop.dump")),
                makeRecord(makeRestore("/Users/ada/Downloads/events.archive", archive), on: cache, outcome: .outcomeUnknown(message: "The connection to the server was lost."), date: ago(3), duration: 61),
                makeRecord(makeRestore("/Users/ada/Downloads/shop-2.dump"), on: shop, outcome: .running, date: ago(1), duration: nil),
            ] {
                record.database = record.wasAnswered ? record.connectionID == shop.id ? "shop" : "events" : nil
                await sink.record(record)
            }
            let model = AgentActivityModel(history: history, sink: sink, running: OneThatRuns())
            await model.load()
            for (name, text) in [("restore-running", "shop-2.dump"), ("restore", "Restore shop.dump"), ("dump-warnings", " to shop.sql"), ("restore-unknown", "events.archive"), ("dump-denied", " to schema.sql"), ("restore-refused", "notes.txt")] {
                model.selection = try #require(model.items.first { $0.summary.contains(text) }).id
                try await snapshot("activity-\(name)", size: CGSize(width: 1_000, height: 640)) { AgentActivityView(model) }
            }
        }

        /// Everything that the log says that runs, does.
        private final class OneThatRuns: RunningRequests {
            func stopState(of request: UUID) -> StopState? { .available }
            func stop(_ request: UUID) {}
        }

        // MARK: Settings

        @Test func skill() async throws {
            func model(_ prepare: (AgentSettingsModel) throws -> Void) async throws -> (TemporaryFolder, AgentSettingsModel) {
                let home = try TemporaryFolder()
                let store = AgentPolicyStore(vault: ConnectionVault(backend: InMemoryVaultBackend()), authenticator: FakeDevice().authenticator())
                let defaults = try #require(UserDefaults(suiteName: "approval-ui-\(UUID().uuidString)"))
                let model = AgentSettingsModel(store: store, tool: CommandLineTool(executable: URL(filePath: "/nothing/\(AppIdentity.cliName)"), name: AppIdentity.cliName), home: home.url, otherFolders: [], defaults: defaults)
                try prepare(model)
                model.lookAtFiles()
                return (home, model)
            }
            func draw(_ name: String, _ prepare: (AgentSettingsModel) throws -> Void) async throws {
                let (home, model) = try await model(prepare)
                try await snapshot("settings-skill-\(name)", size: CGSize(width: 520, height: model.skillProblem == nil ? 240 : 290)) { Form { SkillSection(model: model) }.formStyle(.grouped) }
                withExtendedLifetime(home) {}
            }
            try await draw("missing") { _ in }
            try await draw("installed") { for skill in $0.skills { $0.installSkill(at: skill.id) } }
            try await draw("only-shared") { $0.installSkill(at: .shared) }
            try await draw("outdated") { model in
                model.installSkill(at: model.places.all[1])
                try Data(SealedSkill.seal("---\nname: old\n---\n\nOld\n").utf8).write(to: model.places.file)
            }
            try await draw("edited") { model in
                model.installSkill(at: model.places.all[1])
                let text = try String(contentsOf: model.places.file, encoding: .utf8)
                try Data((text + "Mine").utf8).write(to: model.places.file)
                model.removeSkill(from: .shared)
            }
            try await draw("blocked") { try makeFile(at: $0.places.file, "of someone else") }
        }
    }
}
