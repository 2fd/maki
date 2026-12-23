import DBCore
import DBPolicy
import Foundation
import Testing
@testable import DBAgent
@testable import DBApprovalUI

/// What the panel says about dumps and restores (DMP-13).
struct TransferContentTests {
    private let path = "/Users/ada/dev/shop-api/shop.dump.partial"
    private let writable = makeConnection(access: .readWrite)

    private func transfer(_ content: ApprovalContent) throws -> TransferContent {
        guard case .transfer(let transfer) = content.subject else { throw Timeout(description: "It is not a transfer") }
        return transfer
    }

    @Test func aDumpSaysWhatGoesIntoTheFile() throws {
        let content = ApprovalContent(makeRequest(.dump(DumpRequest(format: .postgresCustom), path: path)))
        #expect(content.action == "dump" && content.approvalAction == "dump")
        #expect(content.authenticationReason == "dump “Shop” (shop) for claude")
        #expect(content.effect == .init(title: "The requester will be able to read everything in this file", tone: .warning))
        // The broker says the same with other words.
        #expect(content.warnings.isEmpty)
        #expect(content.placeDetail == nil)
        let whole = try transfer(content)
        #expect(whole.path == path && whole.hasTemporaryName && whole.sha256 == nil && whole.objects.isEmpty)
        #expect(whole.contents == "The whole database, structure and data")
        #expect(whole.facts == [.init(label: "Format", value: "PostgreSQL custom")])
        #expect(content.announcement == "claude wants to dump Shop, alias shop. Local, Read-only. The file is \(path). The requester will be able to read everything in this file.")
    }

    @Test func aDumpListsTheChosenObjects() throws {
        let objects = [ObjectRef(schema: "public", name: "orders"), ObjectRef(name: "customers")]
        let some = try transfer(ApprovalContent(makeRequest(.dump(DumpRequest(format: .sql, objects: objects, content: .structureOnly), path: "/tmp/a.sql"))))
        #expect(some.objects == ["public.orders", "customers"] && some.contents == "2 objects, structure only" && !some.hasTemporaryName)
        let one = try transfer(ApprovalContent(makeRequest(.dump(DumpRequest(format: .mongoArchive, objects: [ObjectRef(name: "events")]), path: "/tmp/a"), on: makeConnection(engine: .mongodb))))
        #expect(one.contents == "1 collection, structure and data")
        let redis = try transfer(ApprovalContent(makeRequest(.dump(DumpRequest(format: .redisKeys), path: "/tmp/a"), on: makeConnection(engine: .redis))))
        #expect(redis.contents == "Every key of the database")
    }

    @Test func aRestoreSaysWhatTheFileHasAndHowItIsUsed() throws {
        let content = ApprovalContent(makeRequest(makeRestore(), on: writable))
        #expect(content.action == "restore into" && content.approvalAction == "restore")
        #expect(content.authenticationReason == "restore into “Shop” (shop) for claude")
        #expect(content.effect == .init(title: "Writes data", tone: .warning))
        #expect(content.warnings.map(\.message) == ["Runs everything in this file, not only what is listed here."])
        let restore = try transfer(content)
        #expect(restore.path == "/Users/ada/Downloads/shop.dump" && restore.sha256 == sampleHash)
        #expect(restore.objects == ["public.orders", "public.customers"] && restore.contents == "2 objects")
        #expect(restore.facts.map(\.label) == ["Format", "Options", "From"])
        #expect(restore.facts.map(\.value) == ["PostgreSQL custom", "Doesn’t replace what already exists. Leaves out owners and permissions.", "PostgreSQL 17.5, database “shop”"])
        #expect(restore.size == 48_300_000)
    }

    @Test func theOptionsOfARestoreAreWarningsToo() throws {
        let options = RestoreOptions(replacesExisting: true, skipsOwnership: false)
        let content = ApprovalContent(makeRequest(makeRestore(options: options), on: writable))
        #expect(content.effect == .init(title: "Can destroy data", tone: .danger))
        #expect(content.warnings.prefix(2) == [.init(severity: .danger, message: "Runs everything in this file, not only what is listed here."), .init(severity: .danger, message: "Replaces what the database already has.")])
        #expect(content.warnings.last?.severity == .info)
        #expect(try transfer(content).facts.contains(.init(label: "Options", value: "Replaces what already exists. Restores owners and permissions.")))
        // Nobody owns a key.
        let redis = makeRestore("/tmp/a", DumpInspection(format: .redisKeys, engine: .redis, database: "0", items: 1), options: options)
        let cache = ApprovalContent(makeRequest(redis, on: makeConnection(engine: .redis, access: .readWrite))), keys = try transfer(cache)
        #expect(cache.warnings.first?.message == "Runs everything in this file.")
        #expect(keys.facts.contains(.init(label: "Options", value: "Replaces what already exists.")) && keys.contents == "1 key")
        #expect(keys.facts.contains(.init(label: "From", value: "Redis, database 0")))
    }

    /// `mysqldump` writes DROP TABLE before each table, and the option has nothing to do with it.
    @Test func aFileThatDropsIsNotSaidToReplaceNothing() throws {
        let file = DumpInspection(format: .sql, engine: .mysql, objects: ["orders"], isDestructive: true), shop = makeConnection(engine: .mysql, access: .readWrite)
        func options(_ options: RestoreOptions) throws -> String? {
            try transfer(ApprovalContent(makeRequest(makeRestore("/tmp/shop.sql", file, options: options), on: shop))).facts.first { $0.label == "Options" }?.value
        }
        #expect(try options(RestoreOptions()) == "Replaces only what the file itself drops or changes. Leaves out owners and permissions.")
        #expect(try options(RestoreOptions(replacesExisting: true)) == "Replaces what already exists. Leaves out owners and permissions.")
    }

    /// A dump with only data puts every row twice in a table without a key.
    @Test func aFileThatAddsRowsSaysIt() throws {
        func options(_ engine: Engine, replaces: Bool, isDestructive: Bool = false) throws -> String? {
            let file = DumpInspection(format: .sql, engine: engine, objects: ["orders"], isDestructive: isDestructive, warnings: ["The file has rows for orders."], addsRows: true)
            let restore = makeRestore("/tmp/shop.sql", file, options: RestoreOptions(replacesExisting: replaces)), shop = makeConnection(engine: engine, access: .readWrite)
            let content = ApprovalContent(makeRequest(restore, on: shop))
            #expect(content.warnings.contains { $0.message == "The file has rows for orders." })
            return try transfer(content).facts.first { $0.label == "Options" }?.value
        }
        #expect(try options(.mysql, replaces: false) == "Doesn’t replace what already exists. Adds rows to the ones that the tables already have. Leaves out owners and permissions.")
        #expect(try options(.mysql, replaces: false, isDestructive: true)
            == "Replaces only what the file itself drops or changes. Adds rows to the ones that the tables already have. Leaves out owners and permissions.")
        // The app empties the table first.
        #expect(try options(.mysql, replaces: true) == "Replaces what already exists. Leaves out owners and permissions.")
        #expect(try options(.postgres, replaces: true) == "Replaces what already exists. Adds rows to the ones that the tables already have. Leaves out owners and permissions.")
    }

    /// The names of the tables that a view replaces come from the file.
    @Test func whatIsCreatedAgainIsNotAWarning() throws {
        let file = DumpInspection(format: .sql, engine: .postgres, objects: ["orders"], isDestructive: true, replacement: "Drops and creates again 6 tables.")
        let content = ApprovalContent(makeRequest(makeRestore("/tmp/shop.sql", file), on: writable)), restore = try transfer(content)
        #expect(restore.facts.map(\.label) == ["Format", "Options", "Effect", "From"] && restore.facts[2].value == "Drops and creates again 6 tables.")
        #expect(!content.warnings.contains { $0.message.contains("creates again") })
        let hostile = DumpInspection(format: .sql, engine: .mysql, replacement: "a table named a\u{202E}b, a view takes its place.")
        let hidden = ApprovalContent(makeRequest(makeRestore("/tmp/shop.sql", hostile), on: writable))
        #expect(try transfer(hidden).facts.contains { $0.value == "a table named a⟨U+202E⟩b, a view takes its place." })
        #expect(hidden.warnings.contains { $0.message.hasPrefix("Hidden characters in names") })
    }

    @Test func productionAndDestructionComeFirst() {
        let production = makeConnection(environment: .production, access: .readWrite)
        let inspection = DumpInspection(format: .sql, objects: ["a"], isDestructive: true, warnings: ["Creates the extension “dblink”."])
        let restore = ApprovalContent(makeRequest(makeRestore("/tmp/a.sql", inspection), on: production))
        #expect(restore.warnings.map(\.severity) == [.danger, .danger, .danger, .caution, .caution])
        #expect(restore.warnings[0].message == "Runs on a production database.")
        #expect(restore.warnings[1].message == "Runs everything in this file, not only what is listed here.")
        #expect(restore.warnings.contains { $0.message == "Creates the extension “dblink”." })
        let dump = ApprovalContent(makeRequest(.dump(DumpRequest(format: .sql), path: path), on: production))
        #expect(dump.warnings == [.init(severity: .caution, message: "Runs on a production database.")])
    }

    /// The panel leaves out two texts of the broker. If those change, they must not be said twice, nor get lost.
    @Test func nothingThatTheBrokerSaysIsLost() {
        for content in DumpContent.allCases {
            for objects in [nil, [ObjectRef(name: "orders")]] {
                let assessment = TransferChecks.assess(DumpRequest(format: .sql, objects: objects, content: content))
                #expect(assessment.warnings.allSatisfy { ApprovalContent.restatedWarnings.contains($0.message) }, "\(assessment.warnings)")
            }
        }
        let inspection = DumpInspection(format: .sql, isDestructive: true, warnings: ["One.", "Two."])
        let options = RestoreOptions(replacesExisting: true, skipsOwnership: false)
        let said = TransferChecks.assess(inspection, options).warnings.map(\.message), shown = ApprovalContent(makeRequest(makeRestore("/tmp/a", inspection, options: options), on: writable)).warnings.map(\.message)
        #expect(said.filter { !ApprovalContent.restatedWarnings.contains($0) }.count == said.count - 1)
        #expect(Set(shown).isSuperset(of: said.filter { !ApprovalContent.restatedWarnings.contains($0) }))
        #expect(shown.count == said.count)
        // A dump that is not only a read keeps its worse title.
        let base = makeRequest(.dump(DumpRequest(format: .sql), path: path))
        let odd = ApprovalRequest(receivedAt: base.receivedAt, expiresAt: base.expiresAt, peer: base.peer, connection: base.connection, database: nil, operation: base.operation, access: .readWrite,
                                  assessment: StatementAssessment(kind: .unknown, statementCount: 1, warnings: [.init(severity: .info, message: "Something new.")]), reason: nil, rowLimit: 1)
        #expect(ApprovalContent(odd).effect == .init(title: "Unknown effect", tone: .danger))
        #expect(ApprovalContent(odd).warnings.contains { $0.message == "Something new." })
    }

    @Test func everyCharacterOfANameIsShown() throws {
        let hostile = "a\u{202E}b\nc\td\r\ne\u{200B}"
        let shown = "a⟨U+202E⟩b⟨U+000A⟩c⟨U+0009⟩d⟨U+000D⟩⟨U+000A⟩e⟨U+200B⟩"
        #expect(hostile.revealedName == shown)
        #expect("/Users/ada/a “b” ñ.sql".revealedName == "/Users/ada/a “b” ñ.sql")
        // The code itself cannot be faked.
        #expect("⟨U+000A⟩".revealedName == "⟨U+27E8⟩U+000A⟩")
        #expect(try transfer(ApprovalContent(makeRequest(.dump(DumpRequest(format: .sql), path: "/tmp/\(hostile)")))).path == "/tmp/\(shown)")
        let inspection = DumpInspection(format: .sql, source: hostile, database: hostile, objects: [hostile], warnings: [hostile])
        let content = ApprovalContent(makeRequest(makeRestore("/tmp/\(hostile)", inspection), on: writable)), restore = try transfer(content)
        #expect(restore.path == "/tmp/\(shown)")
        #expect(restore.facts.contains { $0.value == "\(shown), database “\(shown)”" })
        #expect(content.warnings.contains { $0.message == shown })
    }

    @Test func hiddenCharactersAreAWarning() {
        func warns(_ operation: AgentOperation) -> Bool { ApprovalContent(makeRequest(operation, on: writable)).warnings.contains { $0.message.hasPrefix("Hidden characters in names are shown as codes") } }
        #expect(warns(.dump(DumpRequest(format: .sql), path: "/tmp/a\u{200B}.sql")))
        for inspection in [DumpInspection(format: .sql, source: "a\u{202E}"), .init(format: .sql, database: "a\n"), .init(format: .sql, objects: ["a", "b\u{200B}"]), .init(format: .sql, warnings: ["\u{202E}"])] {
            #expect(warns(makeRestore("/tmp/a", inspection)))
        }
        #expect(!warns(makeRestore("/tmp/ñandú “1” 日本.sql", DumpInspection(format: .sql, objects: ["público.años"]))))
        #expect(!warns(.dump(DumpRequest(format: .sql, objects: [ObjectRef(name: "orders")]), path: path)))
    }

    /// The longest names that the broker lets through, none of them in ASCII.
    @Test func aHostileFileDoesNotStopTheApp() {
        let name = String(repeating: "\u{65E5}\u{0301}", count: 500)
        let inspection = DumpInspection(format: .sql, source: name, database: name, objects: Array(repeating: name, count: TransferContent.maximumListed), warnings: Array(repeating: name, count: 50))
        let request = makeRequest(makeRestore("/tmp/a", inspection), on: writable)
        let time = ContinuousClock().measure { #expect(ApprovalContent(request).warnings.count > 50) }
        #expect(time < .seconds(5), "\(time)")
    }

    @Test func foldersInHebrewStayInOrder() {
        #expect("/Users/ada/shop.dump".withFoldersInOrder == "/Users/ada/shop.dump")
        #expect("/א/ב.sql".withFoldersInOrder == "/\u{2068}א\u{2069}/\u{2068}ב.sql\u{2069}")
    }

    @Test func aLongListSaysThatItWasCut() throws {
        let inspection = DumpInspection(format: .postgresCustom, engine: .postgres, objects: (1...1_500).map { "public.table_\($0)" })
        let cut = TransferChecks.shortened(inspection)
        #expect(cut.objects.count == TransferContent.maximumListed)
        let content = ApprovalContent(makeRequest(makeRestore("/tmp/a", cut), on: writable))
        #expect(try transfer(content).contents == "\(1_000.formatted()) objects or more")
        #expect(content.warnings.contains { $0.message == "500 more objects are not listed." })
    }

    @Test func whatIsNotKnownIsSaid() throws {
        let empty = try transfer(ApprovalContent(makeRequest(makeRestore("/tmp/a", DumpInspection(format: .sql)), on: writable)))
        #expect(empty.contents == "The file doesn’t list what it has")
        #expect(empty.facts.contains(.init(label: "From", value: "The file doesn’t say")))
        // Only in the log, but it must not break.
        #expect(try transfer(ApprovalContent(makeRequest(.dump(nil, path: "")))).facts == [.init(label: "Format", value: "Unknown")])
        #expect(try transfer(ApprovalContent(makeRequest(.restore(RestoreSource(path: "", size: -1), options: RestoreOptions()), on: writable))).sha256 == nil)
    }

    @Test func aLongPathDoesNotFillTheAnnouncement() {
        let path = "/Users/ada/" + String(repeating: "folder/", count: 140) + "shop.dump"
        let content = ApprovalContent(makeRequest(makeRestore(path), on: writable))
        #expect(content.announcement.contains("…") && content.announcement.contains("folder/shop.dump."))
        #expect(content.announcement.count < 400)
    }

    @Test func noTextRevealsCredentials() {
        for operation in [makeRestore(), .dump(DumpRequest(format: .sql), path: path)] {
            let content = ApprovalContent(makeRequest(operation, on: writable))
            for text in [content.announcement, content.authenticationReason, String(reflecting: content)] { #expect(!text.contains("hunter2") && !text.contains("db.example.com")) }
        }
    }
}
