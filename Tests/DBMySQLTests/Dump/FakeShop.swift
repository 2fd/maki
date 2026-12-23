import DBCore
import DBLanguage
import Foundation
import Synchronization
import System
@testable import DBMySQL

/// What a server has, and its answers to the questions that a dump makes about it. The names of the columns are the ones of the
/// MySQL 8.4 reference manual, sections “SHOW CREATE …” and “INFORMATION_SCHEMA Tables”.
struct FakeShop: Sendable {
    struct Table: Sendable {
        var name: String
        var type = "BASE TABLE"
        var engine: String? = "InnoDB"
        /// Name, type and `Extra`.
        var columns: [(name: String, type: String, extra: String)] = [("id", "int", "")]
        var wire = [FakeShop.integer]
        var rows: [[FakeValue]] = []
        var definition: String?
        var created: String? = "2026-01-01 00:00:00"
        /// Instead of the answer to the statements that start like this.
        var errors: [String: (UInt16, String)] = [:]
        /// Of a view.
        var collation = "utf8mb4_0900_ai_ci"
    }

    struct Code: Sendable {
        var kind: String
        var name: String
        var definition: String?
        var table = ""
        var sqlMode = "STRICT_TRANS_TABLES"
        var collation = "utf8mb4_0900_ai_ci"
        var databaseCollation = "utf8mb4_0900_ai_ci"
    }

    var tables: [Table] = []
    var code: [Code] = []
    /// `nil` for a server that does not know what they are.
    var libraries: [String]?
    /// Of the database.
    var collation = "utf8mb4_0900_ai_ci"
    var grants = ["GRANT ALL PRIVILEGES ON *.* TO `root`@`%` WITH GRANT OPTION"]
    /// Before anything else.
    var override: @Sendable (String, FakeConnection) async throws -> FakeReply? = { _, _ in nil }

    static let varchar = FakeColumn(name: "x"), integer = FakeColumn(name: "x", type: 8, length: 20, characterSet: 63)

    static let creationTimes = "SELECT TABLE_NAME, CREATE_TIME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()"
    static let defaults = "SELECT @@character_set_database, @@collation_database"

    static func text(_ names: String...) -> [FakeColumn] { names.map { FakeColumn(name: $0) } }

    /// The name of a collation starts with the one of its character set.
    static func defaults(_ collation: String) -> FakeReply {
        .rows(text("@@character_set_database", "@@collation_database"), [[.text(String(collation.prefix { $0 != "_" })), .text(collation)]])
    }

    func start(_ options: FakeServer.Options = .init()) async throws -> FakeServer { try await FakeServer(options, respond: { try await respond(to: $0, $1) }) }

    func respond(to sql: String, _ peer: FakeConnection) async throws -> FakeReply? {
        if let reply = try await override(sql, peer) { return reply }
        if sql.hasPrefix("SELECT TABLE_NAME, TABLE_TYPE, ENGINE FROM information_schema.TABLES") {
            return .rows(Self.text("TABLE_NAME", "TABLE_TYPE", "ENGINE"), tables.map { [.text($0.name), .text($0.type), $0.engine.map(FakeValue.text) ?? nil] })
        }
        if sql.contains("information_schema.ENGINES") {
            return .rows(Self.text("ENGINE", "TRANSACTIONS"), [["InnoDB", "YES"], ["MyISAM", "NO"], ["MEMORY", "NO"], ["BLACKHOLE", "NO"], ["ndbcluster", "YES"], ["FEDERATED", nil]])
        }
        if sql.contains("information_schema.TRIGGERS") {
            return .rows(Self.text("TRIGGER_NAME", "EVENT_OBJECT_TABLE"), code.filter { $0.kind == "TRIGGER" }.map { [.text($0.name), .text($0.table)] })
        }
        if sql.contains("information_schema.ROUTINES") {
            return .rows(Self.text("ROUTINE_NAME", "ROUTINE_TYPE"), code.filter { !["TRIGGER", "EVENT"].contains($0.kind) }.map { [.text($0.name), .text($0.kind)] })
        }
        if sql.contains("information_schema.EVENTS") { return .rows(Self.text("EVENT_NAME"), code.filter { $0.kind == "EVENT" }.map { [.text($0.name)] }) }
        if sql.hasPrefix("SHOW GRANTS") { return .rows(Self.text("Grants for root@%"), grants.map { [.text($0)] }) }
        if sql == "SELECT CURRENT_ROLE()" { return .rows(Self.text("CURRENT_ROLE()"), [["NONE"]]) }
        if sql.contains("information_schema.LIBRARIES") {
            guard let libraries else { return .error(1109, "Unknown table 'LIBRARIES' in information_schema", state: "42S02") }
            return .rows(Self.text("LIBRARY_NAME"), libraries.map { [.text($0)] })
        }
        if sql == Self.creationTimes { return .rows(Self.text("TABLE_NAME", "CREATE_TIME"), tables.map { [.text($0.name), $0.created.map(FakeValue.text) ?? nil] }) }
        if sql == Self.defaults { return Self.defaults(collation) }
        if sql == "SELECT @@lower_case_table_names" { return .rows([Self.integer], [["0"]]) }

        for table in tables {
            let name = SQLDialect.mysql.quotedIdentifier(table.name)
            guard sql.hasSuffix(" \(name)") else { continue }
            if let (code, message) = table.errors.first(where: { sql.hasPrefix($0.key) })?.value { return .error(code, message, state: "42000") }
            if sql.hasPrefix("SHOW FIELDS") {
                return .rows(Self.text("Field", "Type", "Null", "Key", "Default", "Extra"), table.columns.map { [.text($0.name), .text($0.type), "YES", "", nil, .text($0.extra)] })
            }
            if sql.hasPrefix("SHOW CREATE VIEW") {
                return .rows(Self.text("View", "Create View", "character_set_client", "collation_connection"),
                             [[.text(table.name), table.definition.map(FakeValue.text) ?? nil, "latin1", .text(table.collation)]])
            }
            if sql.hasPrefix("SHOW CREATE") {
                return .rows(Self.text("Table", "Create Table"), [[.text(table.name), .text(table.definition ?? "CREATE TABLE \(name) (\n  `id` int\n) ENGINE=InnoDB")]])
            }
            if sql.hasPrefix("SELECT") { return .rows(table.wire, table.rows) }
        }
        for item in code where sql == "SHOW CREATE \(item.kind) \(SQLDialect.mysql.quotedIdentifier(item.name))" {
            let text = item.definition.map(FakeValue.text) ?? nil, word = item.kind.capitalized
            let end: [FakeValue] = ["latin1", .text(item.collation), .text(item.databaseCollation)], endNames = Self.text("character_set_client", "collation_connection", "Database Collation")
            return switch item.kind {
            case "TRIGGER": .rows(Self.text("Trigger", "sql_mode", "SQL Original Statement") + endNames + Self.text("Created"), [[.text(item.name), .text(item.sqlMode), text] + end + ["2026-01-01 00:00:00.00"]])
            case "EVENT": .rows(Self.text("Event", "sql_mode", "time_zone", "Create Event") + endNames, [[.text(item.name), .text(item.sqlMode), "SYSTEM", text] + end])
            default: .rows(Self.text(word, "sql_mode", "Create \(word)") + endNames, [[.text(item.name), .text(item.sqlMode), text] + end])
            }
        }
        return nil
    }
}

/// A file without a name, which nobody else can find.
final class ScratchFile: Sendable {
    let descriptor: FileDescriptor

    init(_ content: Data = Data()) throws {
        // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
        let path = FilePath("\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/dbmysql-\(UUID().uuidString)")
        descriptor = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        unlink(path.string)
        try descriptor.writeAll(content)
        try descriptor.seek(offset: 0, from: .start)
    }

    convenience init(_ text: String) throws { try self.init(Data(text.utf8)) }

    deinit { try? descriptor.close() }

    var reader: DumpReader { get throws { try DumpReader(descriptor) } }

    var content: Data {
        get throws {
            let reader = try reader
            return try reader.read(exactly: Int(reader.size))
        }
    }

    var text: String { get throws { String(decoding: try content, as: UTF8.self) } }

    /// The bytes of each statement, as a restore finds them.
    var statements: [Data] {
        get throws {
            var script = try SQLScriptReader(try reader, dialect: .mysql), statements: [Data] = []
            while let item = try script.next() {
                if case .statement(let statement) = item { statements.append(statement.bytes) }
                if let refusal = item.refusal { throw TestFailure(refusal) }
            }
            return statements
        }
    }
}

/// Collects what a dump or a restore says while it works.
final class ProgressLog: Sendable {
    private let entries = Mutex<[DumpProgress]>([])
    var all: [DumpProgress] { entries.withLock { $0 } }
    var handler: DumpProgressHandler { { entry in self.entries.withLock { $0.append(entry) } } }
}

struct Dumped {
    let report: DumpReport
    let file: ScratchFile
    let progress: [DumpProgress]
}

func dump(_ session: MySQLSession, _ request: DumpRequest = DumpRequest(format: .sql)) async throws -> Dumped {
    let file = try ScratchFile(), log = ProgressLog()
    let report = try await session.dump(request, to: DumpWriter(file.descriptor), progress: log.handler)
    return Dumped(report: report, file: file, progress: log.all)
}

func dump(_ shop: FakeShop, _ request: DumpRequest = DumpRequest(format: .sql), _ options: FakeServer.Options = .init()) async throws -> Dumped {
    let server = try await shop.start(options)
    defer { withExtendedLifetime(server) {} }
    return try await dump(try await connect(server, .agent(readOnly: true)), request)
}
