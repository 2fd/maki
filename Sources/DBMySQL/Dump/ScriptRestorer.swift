import DBCore
import DBLanguage
import Foundation

/// Runs an SQL file in a database, one statement at a time and with the bytes that the file has: some are not text, and others are in a
/// character set that the file chose. What the file changes in the session stays until its end, as in `mysql`.
///
/// MySQL cannot undo most of it, so the whole file is checked first, and an error says how far it got.
struct ScriptRestorer {
    private let input: DumpReader
    private let database: String
    private let session: MySQLSession
    /// Tables and views, when the inspection of the file found any.
    private let totalObjects: Int?
    private let options: RestoreOptions
    private let progress: DumpProgressHandler

    /// The server takes `Users` and `users` as the same table.
    private var ignoresCase = false
    private var characterSets = CharacterSetTracker()
    private var ran = 0
    private var hasChanges = false
    /// The current statement goes in the place of something.
    private var isReplacing = false
    private var rows = 0
    /// What the file created or filled so far.
    private var objects: Set<String> = []
    private var relations = 0
    private var current: String?
    private var reportedOffset: Int64 = 0
    private var skippedGrants = 0
    /// What the database had, when the file is going to change it for a while.
    private var ownDefaults: DatabaseDefaults?
    /// The database may have the ones of the file.
    private var hasOtherDefaults = false
    private var warnings = WarningList()
    /// Statements that ended with warnings, without counting the definitions.
    private var warned = 0
    private var unreadWarnings = 0
    /// The ones that run for the rows that the file adds to tables that it does not create.
    private var triggers: String?

    /// Enough of them to understand what happens. Asking for the warnings of millions of statements would take longer than the restore.
    private static let maximumWarned = 200
    /// Of one statement.
    private static let maximumWarnings = 64
    private static let pause: Int64 = 1 << 22

    init(_ input: DumpReader, into database: String, session: MySQLSession, totalObjects: Int, options: RestoreOptions, progress: @escaping DumpProgressHandler) {
        self.input = input
        self.database = database
        self.session = session
        self.totalObjects = totalObjects > 0 ? totalObjects : nil
        self.options = options
        self.progress = progress
    }

    mutating func run() async throws -> DumpReport {
        progress(DumpProgress(current: "Checking the file", totalObjects: totalObjects, totalBytes: input.size))
        do {
            ignoresCase = try await session.rows("SELECT @@lower_case_table_names").first?.first?.text.map { $0 != "0" } ?? false
        } catch DBError.server {
            // A compatible server without the variable.
        }
        do {
            let expectations = try await check()
            try await prepareDefaults(for: expectations)
            try await findTriggers(for: expectations)
        } catch let error as DBError {
            throw error.adding("Nothing was changed.")
        }

        try await session.liftTimeLimits()
        do {
            var script = try SQLScriptReader(input, dialect: .mysql)
            while let item = try await next(&script) {
                guard case .statement(let statement) = item else { continue }
                do { try await run(statement, endingAt: script.offset) } catch let error as DBError { throw await explained(error, at: statement) }
            }
        } catch {
            guard let problem = await putBackDefaults(), let error = error as? DBError else { throw error }
            throw error.adding(problem)
        }
        return await finish()
    }

    // MARK: Before the first change

    /// What the file expects of the database.
    private struct Expectations {
        /// Of the database that it was copied from, if the file says them.
        var defaults: DatabaseDefaults?
        /// It has code that depends on the defaults, before any statement that sets them.
        var usesDefaults = false
        var setsDefaults = false
        /// It sets them for a database with another name.
        var setsOtherDefaults = false

        /// The tables that it makes, or that it drops first, so nothing of the target acts on their rows.
        var made: Set<String> = []
        /// The other ones that it puts rows in, and whether it also takes rows away from them.
        var filled: [String: Bool] = [:]
        var hasMoreTables = false
        /// The ones that it creates. A view can be of another database, and what is written in it goes there.
        private var views: Set<String> = []

        /// More tables than any real database. Without a limit, a file could fill the memory with names.
        private static let maximumTables = 50_000

        /// - Parameter names: The tables that the statement changes, ready to be compared.
        /// - Returns: The view of the file that is one of them, or `nil`.
        func view(changedBy head: StatementHead, _ names: some Sequence<String>) -> String? {
            // `ALTER VIEW` only gives it another definition.
            views.isEmpty || head.kind == "VIEW" ? nil : names.first(where: views.contains)
        }

        mutating func note(_ head: StatementHead, _ key: String, isReplacing: Bool) throws(UnreadableStatement) {
            if head.kind == "VIEW", head.verb == "CREATE" {
                // Also if the file drops it later, because not all servers may do it.
                guard views.count < Self.maximumTables else { throw UnreadableStatement() }
                views.insert(key)
            }
            if head.kind == "TABLE", head.verb == "DROP" || (head.verb == "CREATE" && (!head.isConditional || isReplacing)), !head.isTemporary {
                guard made.count < Self.maximumTables else { return hasMoreTables = true }
                made.insert(key)
            } else if head.fills, !made.contains(key) {
                guard filled.count < Self.maximumTables || filled[key] != nil else { return hasMoreTables = true }
                filled[key] = filled[key] == true || head.verb == "REPLACE"
            }
        }
    }

    private func check() async throws -> Expectations {
        var expectations = Expectations(defaults: try DatabaseDefaults(startOf: input))
        let messageLimit = await session.messageLimit
        var script = try SQLScriptReader(input, dialect: .mysql), lastPause: Int64 = 0, lastSign = ContinuousClock.now
        var characterSets = CharacterSetTracker()
        while let item = try script.next() {
            if let refusal = item.refusal { throw DBError.unsupported(refusal) }
            if case .statement(let statement) = item {
                try MySQLSession.checkSize(statement.bytes.count, limit: messageLimit, named: "The statement of line \(statement.line)")
                try checkDatabase(of: statement, characterSets.current, &expectations)
                try follow(statement, in: &characterSets)
            }
            // A file of several GB must not keep a thread of the pool for itself.
            if script.offset - lastPause > Self.pause {
                lastPause = script.offset
                try await session.checkCancellation()
                await Task.yield()
                // Nor a connection without use, because a firewall may forget it.
                if .now - lastSign > session.tuning.idleLimit {
                    lastSign = .now
                    try await send("DO 0")
                }
            }
        }
        return expectations
    }

    /// Everything that the statement changes must be in the target, for any server that can get it. When nobody can say what it changes, that
    /// is a reason to stop too.
    private func checkDatabase(of statement: SQLScriptStatement, _ characterSet: ClientCharacterSet, _ expectations: inout Expectations) throws {
        let verb = statement.verb
        // They are left out.
        if options.skipsOwnership, Self.givesPrivileges(verb) { return }
        let heads: [StatementHead]
        do { heads = try StatementHead.all(statement.bytes, characterSet) } catch { throw unreadable(statement) }
        guard let head = heads.first, head.agrees(with: statement.summary) else { throw unreadable(statement) }
        for head in heads where try !isAlreadyDone(head, line: statement.line) {
            guard let (other, name) = head.databases.first(where: { !isSame($0.key, database) }) else { continue }
            let place = "the database “\(other.printable)”, and this restore is only for “\(database)”."
            throw DBError.unsupported("Line \(statement.line): " + (name == head.fullName && statement.summary.hasSuffix(name)
                ? "\(statement.summary) is in \(place)" : "\(statement.summary) also changes “\(name.printable)”, which is in \(place)"))
        }
        try checkCalls(of: statement, head)
        for head in heads {
            guard let view = expectations.view(changedBy: head, head.changedTables.lazy.map(folded)) else { continue }
            throw DBError.unsupported("Line \(statement.line): \(statement.summary.printable) changes the tables of the view “\(view.printable)” of the file, which can be in "
                + "another database, and this restore is only for “\(database)”.")
        }

        if head.kind == "DATABASE", !head.defaults.isEmpty {
            if verb == "CREATE", expectations.defaults == nil { expectations.defaults = head.defaults }
            if verb == "ALTER" { expectations.setsDefaults = true }
            if setsOtherDefaults(head) { expectations.setsOtherDefaults = true }
        } else if verb == "CREATE", !expectations.setsDefaults, ObjectDefinition.Kind(rawValue: head.kind)?.isCode == true {
            expectations.usesDefaults = true
        }
        if let table = head.lastName {
            do { try expectations.note(head, folded(table), isReplacing: options.replacesExisting) } catch { throw unreadable(statement) }
        }
    }

    /// The functions of another database can change it, and a function can change a sequence. What the file creates can have them, because nothing of it runs yet.
    private func checkCalls(of statement: SQLScriptStatement, _ head: StatementHead) throws {
        if Self.givesPrivileges(head.verb) || head.kind == "VIEW" || ObjectDefinition.Kind(rawValue: head.kind)?.isCode == true { return }
        guard let calls = statement.qualifiedCalls else { throw unreadable(statement) }
        guard let (other, name) = calls.sorted(by: { $0.key < $1.key }).first(where: { !isSame($0.key, database) }) else { return }
        throw DBError.unsupported("Line \(statement.line): \(statement.summary.printable) uses “\(name.printable)”, which is in the database "
            + "“\(other.printable)”, and this restore is only for “\(database)”.")
    }

    private static func givesPrivileges(_ verb: String) -> Bool { verb == "GRANT" || verb == "REVOKE" }

    private func unreadable(_ statement: SQLScriptStatement) -> DBError {
        .unsupported("Line \(statement.line): this app cannot tell all that \(statement.summary.printable) changes, "
            + "and this restore is only for “\(database)”.")
    }

    private func follow(_ statement: SQLScriptStatement, in characterSets: inout CharacterSetTracker) throws {
        guard statement.verb == "SET" else { return }
        do { try characterSets.observe(statement.bytes) } catch {
            throw DBError.unsupported("Line \(statement.line): this app cannot tell which character set the file has from here on, "
                + "so it could read the rest in another way than the server.")
        }
    }

    /// Whether the statement chooses or creates the database that is in use. Any other database is an error: the target is the one that
    /// the user confirmed.
    private func isAlreadyDone(_ head: StatementHead, line: Int) throws -> Bool {
        guard head.verb == "USE" || head.kind == "DATABASE" else { return false }
        let isTarget = head.lastName.map { isSame($0, database) }
        switch head.verb {
        case "DROP":
            throw DBError.unsupported("Line \(line): DROP DATABASE deletes a whole database, which is not allowed in a restore. "
                + "Make the copy without “--add-drop-database”.")
        case "ALTER":
            guard let name = head.lastName, !isSame(name, database), !setsOtherDefaults(head) else { return false }
            throw DBError.unsupported("Line \(line): the file changes the database “\(name)”, and this restore is only for “\(database)”.")
        case "USE", "CREATE": if isTarget == true { return true }
        default: break
        }
        let name = head.lastName.map { "the database “\($0)”" } ?? "another database"
        throw DBError.unsupported("Line \(line): the file is for \(name), and this restore is only for “\(database)”. "
            + "Choose that database as the target, or make the copy without “--databases”.")
    }

    // MARK: Defaults of the database

    /// `mysqldump` writes this around the code that was created when its database had other defaults, also in a file that can go to a
    /// database with any name.
    private func setsOtherDefaults(_ head: StatementHead) -> Bool {
        guard head.verb == "ALTER", head.kind == "DATABASE", head.name.count == 1, let name = head.lastName else { return false }
        return !isSame(name, database) && !head.defaults.isEmpty && !head.hasOtherOptions
    }

    private mutating func prepareDefaults(for expectations: Expectations) async throws {
        guard expectations.setsOtherDefaults || (expectations.usesDefaults && expectations.defaults != nil) else { return }
        let own = try await session.databaseDefaults()
        if expectations.setsOtherDefaults {
            guard let own else {
                throw DBError.unsupported("The file changes the default character set of its database to create some of its code, and the server "
                    + "does not say which one “\(database)” has, so it could not be put back.")
            }
            ownDefaults = own
        }
        if expectations.usesDefaults, let own, let source = expectations.defaults, source.contradicts(own) {
            warnings.append("The database of the copy had \(source.sql), and “\(database)” has \(own.sql). The triggers, procedures, functions and events of the file "
                + "use the ones of “\(database)” for the text that does not say its own, so they can compare it in another way or fail.")
        }
    }

    /// - Returns: What the user must know when it was not possible.
    private func putBackDefaults() async -> String? {
        guard hasOtherDefaults, let ownDefaults else { return nil }
        do {
            // By itself, the last one would save the transaction that the file left open.
            for sql in ["ROLLBACK", "UNLOCK TABLES", "ALTER DATABASE \(ownDefaults.sql)"] { _ = try await session.send(sql, .protected) }
            return nil
        } catch {
            return "“\(database)” may still have the default character set of the file. To put its own back, run "
                + "ALTER DATABASE \(SQLDialect.mysql.quotedIdentifier(database)) \(ownDefaults.sql)."
        }
    }

    // MARK: Triggers

    /// Nobody can undo what they do, so their names must be known before the first row.
    private mutating func findTriggers(for expectations: Expectations) async throws {
        guard !expectations.filled.isEmpty || expectations.hasMoreTables else { return }
        let rows: [ResultRow]
        do {
            rows = try await session.rows("SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE, EVENT_MANIPULATION FROM information_schema.TRIGGERS "
                + "WHERE TRIGGER_SCHEMA = DATABASE() ORDER BY EVENT_OBJECT_TABLE, TRIGGER_NAME").filter { $0.count == 3 }
        } catch DBError.server(let error) {
            return warnings.append("The file adds rows to tables that it does not create, and the server does not say which triggers they have. "
                + error.message.printable)
        }
        let names = rows.compactMap { row -> String? in
            guard let name = row[0].text, let table = row[1].text, let events = row[2].text else { return nil }
            // `REPLACE` deletes the row that was there.
            let removes = expectations.hasMoreTables ? true : expectations.filled[folded(table)]
            guard let removes, events.contains("INSERT") || (removes && events.contains("DELETE")) else { return nil }
            return "\(name) of \(table)"
        }
        guard !names.isEmpty else { return }
        triggers = quotedList(names)
        let current = "Adding rows to tables with triggers: \(quotedList(names))"
        progress(DumpProgress(current: current, totalObjects: totalObjects, totalBytes: input.size))
    }

    // MARK: Names

    private func isSame(_ name: String, _ other: String) -> Bool { folded(name).utf8.elementsEqual(folded(other).utf8) }
    private func folded(_ name: String) -> String { ignoresCase ? name.lowercased() : name }

    /// The same for `users` and `shop.users`, and another one for a table that is called `` `shop.users` ``: a table that looked like another one
    /// would lose the rows that it just got.
    private func key(_ head: StatementHead) -> String { folded(head.lastName ?? "") }

    // MARK: Statements

    private mutating func run(_ statement: SQLScriptStatement, endingAt offset: Int64) async throws {
        let verb = statement.verb
        isReplacing = false
        if options.skipsOwnership, Self.givesPrivileges(verb) { return skippedGrants += 1 }

        var bytes = statement.bytes, borrowsDefaults = false
        let head: StatementHead
        do { head = try StatementHead(bytes, .init(characterSet: characterSets.current)) } catch { throw unreadable(statement) }
        try follow(statement, in: &characterSets)
        if try isAlreadyDone(head, line: statement.line) { return }
        let relation = head.relation, creates = verb == "CREATE"
        if setsOtherDefaults(head) {
            borrowsDefaults = true
            bytes = Data("ALTER DATABASE \(head.defaults.sql)".utf8)
        }
        if options.replacesExisting { try await makeRoom(for: head) }
        if options.skipsOwnership, let definer = head.definer {
            bytes.removeSubrange((bytes.startIndex + definer.lowerBound)..<(bytes.startIndex + definer.upperBound))
        }
        if relation != nil {
            if objects.insert(key(head)).inserted { relations += 1 }
        } else if creates {
            objects.insert(statement.summary)
        }
        report(relation ?? (creates ? statement.summary : current), offset: offset)

        let results: [StatementResult], hadOtherDefaults = hasOtherDefaults
        hasOtherDefaults = hadOtherDefaults || borrowsDefaults
        do {
            results = try await session.send(bytes, .user(isRead: false), rowLimit: 0)
        } catch DBError.server(let error) {
            // Any other error leaves the doubt.
            hasOtherDefaults = hadOtherDefaults
            throw DBError.server(error)
        }
        ran += 1
        hasChanges = hasChanges || isReplacing || !["LOCK", "SELECT", "SET", "START", "UNLOCK"].contains(verb)
        // A server can say any number.
        for result in results where head.fills { rows = min(rows, .max / 2) + min(Int(clamping: result.affectedRows ?? 0), .max / 2) }
        if results.contains(where: { $0.warningCount > 0 }) { try await readWarnings(of: statement) }
    }

    /// Takes away what the database has with the name of something that the file is about to create, or the rows of a table that it is
    /// about to fill. Only once for each: a file can create a view twice, the first time as a stand-in.
    private mutating func makeRoom(for head: StatementHead) async throws {
        guard !head.name.isEmpty, head.qualifier.map({ isSame($0, database) }) ?? true, !head.isTemporary else { return }
        let written = Data(head.name.joined(separator: Data(".".utf8)))
        let commands: [String]
        switch (head.verb, head.kind) {
        case ("CREATE", "TABLE"), ("CREATE", "VIEW"), ("CREATE", "SEQUENCE"):
            guard !objects.contains(key(head)) else { return }
            // A table can take the place of a view. With IF EXISTS, the first one ignores a view.
            commands = ["DROP TABLE IF EXISTS", "DROP VIEW IF EXISTS"]
        case ("CREATE", "TRIGGER"), ("CREATE", "PROCEDURE"), ("CREATE", "FUNCTION"), ("CREATE", "EVENT"), ("CREATE", "PACKAGE"), ("CREATE", "PACKAGE BODY"):
            commands = ["DROP \(head.kind) IF EXISTS"]
        case ("INSERT", _), ("REPLACE", _), ("LOAD", _), ("LOCK", _):
            // Before LOCK TABLES, because some servers cannot empty a table that is locked.
            guard objects.insert(key(head)).inserted else { return }
            relations += 1
            commands = ["TRUNCATE TABLE"]
        default:
            return
        }
        isReplacing = true
        // Other tables may point to this one.
        try await send("SET @dump_key_checks = @@foreign_key_checks, foreign_key_checks = 0")
        // The name as the file has it, because the session reads this in the character set that the file chose.
        for command in commands { _ = try await session.send(Data("\(command) ".utf8) + written, .user(isRead: false)) }
        try await send("SET foreign_key_checks = @dump_key_checks")
    }

    private func send(_ sql: String) async throws { _ = try await session.send(sql, .user(isRead: false)) }

    /// The file was read to its end a moment ago, so a problem here is one of the disk.
    private func next(_ script: inout SQLScriptReader) async throws -> SQLScriptItem? {
        do {
            let item = try script.next()
            if let refusal = item?.refusal { throw DBError.unsupported(refusal) }
            return item
        } catch let error as DBError {
            throw error.adding(await outcome())
        }
    }

    // MARK: Telling what happened

    private mutating func report(_ name: String?, offset: Int64) {
        guard name != current || offset - reportedOffset > 1 << 18 else { return }
        current = name
        reportedOffset = offset
        progress(DumpProgress(current: name, completedObjects: max(0, relations - 1), totalObjects: totalObjects, bytes: offset, totalBytes: input.size))
    }

    private mutating func readWarnings(of statement: SQLScriptStatement) async throws {
        // In a definition, a warning can mean that the table is not the one of the file. There are not so many as to leave some without reading.
        let isDefinition = ["ALTER", "CREATE"].contains(statement.verb)
        if !isDefinition {
            warned += 1
            guard warned <= Self.maximumWarned else { return unreadWarnings += 1 }
        }
        let rows = try await session.rows("SHOW WARNINGS LIMIT \(Self.maximumWarnings)").filter { $0.count == 3 }
        if rows.isEmpty { unreadWarnings += 1 }
        var problems: [(key: String, text: String, count: Int)] = []
        for row in rows where row[0].text != "Note" {
            let code = row[1].text ?? "", message = row[2].text ?? ""
            guard !ServerErrorCode.harmless.contains(code) else { continue }
            // Many rows of an INSERT can have the same problem, and each message has the number of its row.
            let key = isDefinition ? "\(code) \(message)" : code
            if let index = problems.firstIndex(where: { $0.key == key }) {
                problems[index].count += 1
            } else {
                problems.append((key, "\(message.printable) (\(code.printable))", 1))
            }
        }
        for problem in problems {
            let others = problem.count - 1, least = rows.count == Self.maximumWarnings ? "at least " : ""
            warnings.append("Line \(statement.line), \(statement.summary): \(problem.text)" + (others > 0 ? ", and \(least)\(others) more like it" : ""))
        }
    }

    private mutating func finish() async -> DumpReport {
        if let triggers {
            warnings.append("The file added rows to tables that it did not create. Their triggers ran for each one, and could change it "
                + "or write in other tables: \(triggers).")
        }
        if unreadWarnings > 0 { warnings.append("\(counted(unreadWarnings, "more statement")) ended with warnings that were not read.") }
        if skippedGrants > 0 { warnings.append("Left out: \(counted(skippedGrants, "statement")) that give or take privileges.") }
        if await session.serverStatus.contains(.inTransaction) {
            warnings.append("The file does not commit its last transaction, so the server undid what came after the last COMMIT.")
        }
        if let problem = await putBackDefaults() { warnings.append(problem) }
        progress(DumpProgress(completedObjects: relations, totalObjects: totalObjects, bytes: input.size, totalBytes: input.size))
        return DumpReport(objects: objects.count, items: rows, bytes: input.size, warnings: warnings.all)
    }

    /// The error, with its place in the file and what it leaves in the database.
    private func explained(_ error: DBError, at statement: SQLScriptStatement) async -> DBError {
        var text = "It stopped at line \(statement.line), \(statement.summary)."
        if !options.skipsOwnership, case .server(let reason) = error, reason.code == ServerErrorCode.missingPrivilege,
           (try? StatementHead(statement.bytes))?.definer != nil {
            text += " To restore it with this user, do not restore the owners."
        }
        return error.adding("\(text) \(await outcome(of: statement))")
    }

    /// Any other statement commits before it does its work, so the transaction ended even if the statement fails.
    private static let keepsTransaction: Set = ["DELETE", "DO", "INSERT", "LOAD", "REPLACE", "SELECT", "SET", "UPDATE"]

    /// What a restore that failed leaves in the database.
    private func outcome(of failed: SQLScriptStatement? = nil) async -> String {
        var text = hasChanges ? "Before it, \(counted(ran, "statement")) had run, and MySQL cannot undo that." : "Nothing was changed before it."
        if isReplacing { text += " What it replaces may be gone already." }
        if let triggers, rows > 0 { text += " These triggers ran for the rows before it, and could write in other tables: \(triggers)." }
        if failed.map({ Self.keepsTransaction.contains($0.verb) }) ?? true, await session.serverStatus.contains(.inTransaction) {
            text += " Only what came after the last COMMIT is undone."
        }
        return text
    }
}

private extension SQLScriptStatement {
    /// In uppercase.
    var verb: String { String(summary.prefix { $0 != " " }) }
}
