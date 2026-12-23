import DBCore
import Foundation

/// One piece of an SQL file.
public enum SQLScriptItem: Sendable, Hashable {
    case statement(SQLScriptStatement)
    /// `COPY … FROM stdin`: `copyData` items follow, and then one `copyEnd`.
    case copy(SQLScriptStatement)
    /// Raw bytes, exactly as in the file. A piece can end in the middle of a row.
    case copyData(Data)
    case copyEnd
    case clientCommand(SQLClientCommand)

    /// Why a restore must stop here (DMP-10), for people. `nil` when the item can go on to the server, or be ignored if it is a command.
    public var refusal: String? {
        switch self {
        case .statement(let statement), .copy(let statement): statement.refusal
        case .clientCommand(let command): command.refusal
        case .copyData, .copyEnd: nil
        }
    }
}

public struct SQLScriptStatement: Sendable, Hashable {
    /// Exactly as in the file, without the comments before it nor the terminator. Not always UTF-8: `mysqldump` writes the value of a
    /// `BLOB` as it is, and MySQL expects those same bytes.
    public let bytes: Data
    /// Position of `bytes` in the file.
    public let offset: Int64
    /// The first line of the file is 1.
    public let line: Int
    /// False when the file ends first, which happens at the end of a file that is cut.
    public let isTerminated: Bool
    let readings: StatementReadings
    let dialect: SQLDialect

    /// Fails if the statement is not UTF-8.
    public func text() throws -> String {
        guard let text = String(validating: bytes, as: UTF8.self) else { throw notText }
        return text
    }

    func checkText() throws {
        // Most statements only have ASCII, and there is nothing to decode.
        let isASCII = bytes.withUnsafeBytes { $0.allSatisfy { $0 < 0x80 } }
        if !isASCII, String(validating: bytes, as: UTF8.self) == nil { throw notText }
    }

    private var notText: DBError {
        var decoder = UTF8(), iterator = bytes.makeIterator(), line = line
        while case .scalarValue(let scalar) = decoder.decode(&iterator) { if scalar == "\n" { line += 1 } }
        return .file("Line \(line) has text that is not UTF-8.")
    }

    /// The table or view that it creates or fills, as in `public.users`.
    public var relation: String? { subject.relation }

    /// What it does and to what, as in `CREATE TABLE public.users`, for progress and errors. It never has a value of the statement.
    public var summary: String { subject.summary }

    /// Why a restore must stop here (DMP-10), for people.
    public var refusal: String? { refusalReason.map { "Line \(line): \($0)" } }

    var refusalReason: String? {
        switch dialect {
        case .postgres: postgresRefusal
        case .mysql: readings.ambiguity ?? (subject.verb == "LOAD" && readings.all.contains(where: \.readsLocalFile)
            ? "LOAD DATA LOCAL reads a file of this Mac, which is not allowed in a restore." : nil)
        case .sqlite: sqliteRefusal
        case .bigquery: "This app cannot read SQL files of \(dialect.engine.displayName) yet."
        }
    }

    private var postgresRefusal: String? {
        let outline = readings.main
        if let verb = outline.foreignVerb {
            return "\(summary.forDisplay) has the statement \(verb.forDisplay) in its body, which PostgreSQL does not accept there."
        }
        switch subject.verb {
        case "COPY":
            guard let target = CopyTarget(outline) else { return "This app cannot read what this COPY does, and it could run a program on the server." }
            return target.isProgram ? "COPY … PROGRAM runs a program on the server, which is not allowed in a restore." : nil
        case "SET":
            // `SET U&"…" = x` can be about any setting.
            if outline.tokens.contains(where: { $0.kind == .quotedIdentifier && $0.name(in: .postgres) == nil }) { return "This app cannot read what this SET changes." }
            guard let change = SettingChange.all(in: outline, dialect: .postgres).first, change.name == "client_encoding",
                  change.text.map(PostgresEncoding.keepsQuotes) != true else { return nil }
            return """
                The file says that its text is in \(change.text?.forDisplay ?? "another encoding"), and this app reads it as UTF-8, where a string can end \
                in another place. Make the dump with “--encoding=UTF8”.
                """
        default: return nil
        }
    }

    var subject: StatementSubject { StatementSubject(readings.main, dialect: dialect) }

    /// MySQL: the functions and sequences that it uses by the name of their database, as `other` and `other.f`, for any server that can get it. What a
    /// view or a routine calls is here too, although it does not run when it is created. `nil` if there are more than this app reads.
    public var qualifiedCalls: [String: String]? {
        let names = readings.all.map(\.names)
        guard names.allSatisfy({ !$0.hasMoreDatabases }) else { return nil }
        return names.reduce(into: [:]) { $0.merge($1.databases) { first, _ in first } }
    }

    /// `TRIGGER`, `INDEX`… of a `CREATE`, `ALTER` or `DROP`.
    public var objectKind: String { subject.kind }
    public var objectName: [String] { subject.name }
    /// The table of a trigger, an index, a policy or a rule.
    public var objectOwner: [String] { subject.owner }
}

/// A line for `psql` or `mysql`, like `\connect shop` or `DELIMITER ;;`. The app never runs one.
public struct SQLClientCommand: Sendable, Hashable {
    /// As written, like `\!` or `source`.
    public let name: String
    public let offset: Int64
    public let line: Int
    /// It is one of those that the dump tools write, and there is nothing to do with it.
    public let isAccepted: Bool

    /// Why a restore must stop here (DMP-10), for people.
    public var refusal: String? { refusalReason.map { "Line \(line): \($0)" } }

    var refusalReason: String? { isAccepted ? nil : "\(name) is a command for psql or mysql, which are not used in a restore." }
}

/// What `COPY` reads or writes.
struct CopyTarget {
    enum Place { case client, serverFile, program }
    let place: Place
    let isInput: Bool

    var isProgram: Bool { place == .program }

    /// `nil` when the statement is not a `COPY`, or it is written in a way that this app does not know.
    init?(_ outline: StatementOutline) {
        var cursor = TokenCursor(outline, dialect: .postgres)
        guard cursor.skip("COPY") else { return nil }
        _ = cursor.skip("BINARY")
        // `COPY (SELECT …) TO` has no name, and the columns of a table are optional.
        _ = cursor.name()
        _ = cursor.skipGroup()
        // Until PostgreSQL 11.
        _ = cursor.skip("WITH", "OIDS")
        isInput = cursor.keyword == "FROM"
        guard cursor.skip(anyOf: ["FROM", "TO"]) else { return nil }
        if cursor.keyword == "PROGRAM" {
            place = .program
        } else if cursor.keyword == "STDIN" || cursor.keyword == "STDOUT" {
            place = .client
        } else if cursor.current?.kind == .string {
            place = .serverFile
        } else {
            return nil
        }
    }
}

extension StatementOutline {
    /// `LOAD DATA … LOCAL INFILE`
    var readsLocalFile: Bool { tokens.prefix { $0.keyword != "INFILE" }.contains { $0.keyword == "LOCAL" } }
}
