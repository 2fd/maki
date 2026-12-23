import DBCore

/// What the statements take away, create and fill, for every dialect.
extension ScriptSurvey {
    /// - Parameter readings: The same statement as each group of servers reads it. A `CREATE` or a `DROP` is only safe if all of them say so.
    mutating func followEffects(of readings: [Statement]) {
        guard var first = readings.first else { return }
        let others = readings.dropFirst()
        for other in others.map(\.subject) where (other.verb, other.kind) == (first.verb, first.kind) {
            first.subject.otherNames += other.names.filter { !first.subject.names.contains($0) }
            first.subject.isConditional = first.subject.isConditional || other.isConditional
            // Only the server that takes it for a temporary table leaves the real one as it is.
            let isTemporary = first.subject.isTemporary && other.isTemporary, isInSome = first.subject.isTemporary || other.isTemporary
            first.subject.isTemporary = first.verb == "DROP" ? isTemporary : isInSome
            first.subject.replaces = first.subject.replaces || other.replaces
        }
        followCode(of: first)
        followEffects(of: first)
        for other in others where (other.verb, other.kind) != (first.verb, first.kind) || first.verb == "ALTER" { followEffects(of: other) }
    }

    private mutating func followEffects(of statement: Statement) {
        let subject = statement.subject, outline = statement.outline
        switch statement.verb {
        case "CREATE":
            if subject.replaces, statement.kind == "TABLE" { effects.drop(subject.name, of: subject, line: statement.line) }
            effects.create(subject, line: statement.line)
            if ["TABLE", "FOREIGN TABLE"].contains(statement.kind) { followParents(statement) }
        case "DROP": followDrop(statement)
        case "ALTER": followAlter(statement)
        case "TRUNCATE":
            for name in subject.names where effects.empty(name) {
                add("\(subject.summary(of: name).forDisplay) deletes all the rows of the table.", about: .deletions, statement)
            }
            if dialect.has(.cascade), outline.cascades { note(statement, .deletions, "also empties the tables that refer to it, because of its CASCADE.") }
            for name in subject.names {
                for other in effects.joined(with: name) {
                    add("\(subject.summary(of: name).forDisplay) also deletes the rows of \(other.forDisplay), which it joins.", about: .deletions, statement)
                }
            }
            if subject.hasMoreNames(in: outline) { note(statement, .deletions, "empties more tables than this app reads.") }
        case "RENAME" where statement.kind == "TABLE":
            for (index, name) in subject.names.enumerated() where index.isMultiple(of: 2) {
                add("\(subject.summary(of: name).forDisplay) moves a table, which is not usual in a dump.", about: .deletions, statement)
            }
            if outline.isTruncated { note(statement, .deletions, "moves more tables than this app reads.") }
            for name in subject.names { effects.forget(name) }
            code.link()
        case "INSERT", "REPLACE", "LOAD": followRows(statement)
        case "COPY":
            if CopyTarget(outline)?.isInput == true { followRows(statement) }
        case "SELECT": followCall(statement)
        case "USE": effects.look(in: subject.name)
        case "SET", "RESET", "DISCARD": if dialect.has(.searchPath) { followSearchPath(statement) }
        case "ROLLBACK", "ABORT": effects.rollBack()
        default: break
        }
    }

    private mutating func followRows(_ statement: Statement) {
        for trigger in code.triggers(on: statement.subject.name.last) {
            isDestructive = true
            add("\(trigger.forDisplay) comes before the rows of \(statement.name.forDisplay), so it runs for each one of the file.", about: .changes, statement)
        }
        guard let kind = effects.fill(statement.subject.name) else { return }
        note(statement, .changes, kind == "FOREIGN TABLE" ? "puts rows in another server." : "puts rows in the tables of a view.")
    }

    /// `CREATE TABLE a PARTITION OF b`, `CREATE TABLE a (…) INHERITS (b, c)`, and in MySQL `CREATE TABLE a (…) ENGINE=MERGE UNION=(b, c)`
    private mutating func followParents(_ statement: Statement) {
        let outline = statement.outline, name = statement.subject.name
        var cursor = TokenCursor(Array(outline.tokens.dropFirst(statement.subject.length)), dialect: dialect)
        if dialect.has(.inheritance), cursor.skip("PARTITION", "OF") {
            code.link()
            effects.join(name, to: cursor.name())
        }
        cursor = TokenCursor(outline.parents, dialect: dialect)
        // `UNION (SELECT …)`
        let isQuery = dialect.has(.mergeTables) && ["SELECT", "TABLE", "VALUES", "WITH"].contains(cursor.keyword)
        guard !outline.parents.isEmpty, !isQuery else { return }
        code.link()
        repeat { effects.join(name, to: cursor.name()) } while cursor.skip(symbol: ",")
        if outline.hasMoreParents { note(statement, .changes, "puts its rows in more tables than this app reads.") }
    }

    // MARK: Deletions

    /// The rules of each engine talk about these.
    private static let kindsOfServer: Set = [
        "DATABASE", "GROUP", "INSTANCE", "LOGFILE GROUP", "OWNED", "PREPARE", "RESOURCE GROUP", "ROLE", "TABLESPACE", "UNDO", "USER",
    ]

    private mutating func followDrop(_ statement: Statement) {
        let subject = statement.subject
        if statement.kind == "OWNED" { note(statement, .deletions, "deletes everything that the user has in the database.") }
        guard !Self.kindsOfServer.contains(statement.kind) else { return }
        if subject.hasMoreNames(in: statement.outline) { note(statement, .deletions, "deletes more things than this app reads.") }
        let cascades = dialect.has(.cascade) && statement.outline.cascades
        if statement.kind == "SCHEMA" {
            guard dialect.has(.schemas) else { return }
            for name in subject.names {
                let what = cascades ? "deletes the schema with everything that it has." : "deletes the schema, which has to be empty by then."
                add("\(subject.summary(of: name).forDisplay) \(what)", about: .deletions, statement)
            }
            return
        }
        for name in subject.names { effects.drop(name, of: subject, line: statement.line) }
        if cascades { note(statement, .deletions, "also deletes everything that depends on it, because of its CASCADE.") }
    }

    private static let relationKinds: Set = ["TABLE", "VIEW", "MATERIALIZED VIEW", "FOREIGN TABLE"]

    private mutating func followAlter(_ statement: Statement) {
        let outline = statement.outline, rest = outline.tokens.dropFirst(statement.subject.length)
        guard !Self.kindsOfServer.contains(statement.kind) else { return }
        var first = TokenCursor(Array(rest.prefix { !$0.isSymbol(",") }), dialect: dialect)
        _ = first.skip(symbol: "*")
        // MariaDB
        if dialect.has(.alterWaits) { if first.skip("WAIT") { first.advance() } else { _ = first.skip("NOWAIT") } }
        let actions = [first] + outline.laterActions.map { TokenCursor($0, dialect: dialect) }
        guard Self.relationKinds.contains(statement.kind) else {
            // `ALTER FUNCTION a (b) RENAME TO c`, `ALTER TYPE a SET SCHEMA b`
            if rest.contains(where: { $0.keyword == "RENAME" }) || zip(rest, rest.dropFirst()).contains(where: { ($0.keyword, $1.keyword) == ("SET", "SCHEMA") }) {
                isDestructive = true
                note(statement, .deletions, "gives another name or schema to something, which is not usual in a dump.")
            }
            if statement.kind == "SCHEMA" { moveEverything() }
            if statement.kind == "TYPE" { for var action in actions { _ = noteLoss(&action, statement) } }
            return
        }

        let isOwn = effects.hasCreated(statement.subject.name)
        for action in actions { follow(action, of: statement, isOwn) }
        if dialect.has(.mergeTables) { followParents(statement) }
        if outline.hasMoreActions, !isOwn || !outline.words.isDisjoint(with: ["ATTACH", "CONVERT", "EXCHANGE", "INHERIT", "RENAME"]) {
            isDestructive = true
            moveEverything()
            note(statement, .deletions, "makes more changes than this app reads.")
        }
        if dialect.has(.cascade), !isOwn, outline.cascades, outline.words.contains("DROP") {
            note(statement, .deletions, "also deletes everything that depends on what it drops, because of its CASCADE.")
        }
    }

    /// From now on, any table can have another name, or the rows of another one: a file could hide with it what it drops later.
    private mutating func moveEverything() {
        effects.forgetAll()
        code.link()
    }

    /// - Parameter isOwn: The file created the table. A dump alters no other one, except for what does not touch its data.
    private mutating func follow(_ action: TokenCursor, of statement: Statement, _ isOwn: Bool) {
        var action = action
        let name = statement.subject.name
        if action.keyword == "RENAME" || action.skip("SET", "SCHEMA") {
            effects.forget(name)
            code.link()
        } else if dialect.has(.partitionActions), action.keyword == "EXCHANGE" {
            isDestructive = true
            moveEverything()
            return note(statement, .deletions, "exchanges its rows with the ones of another table.")
        } else if skipPartitionToJoin(&action) {
            return follow(joinOf: action.name(), to: name, statement)
        } else if dialect.has(.inheritance), action.skip("INHERIT") {
            return follow(joinOf: name, to: action.name(), statement)
        }
        guard !isOwn, !noteLoss(&action, statement), !keepsData(action) else { return }
        isDestructive = true
        note(statement, .deletions, "changes a \(statement.kind.lowercased()) that can be there before the restore, which can lose data or break what uses it.")
    }

    /// `CONVERT TABLE a TO PARTITION p` of MariaDB, and `ATTACH PARTITION a`. The name of the table comes next.
    private func skipPartitionToJoin(_ action: inout TokenCursor) -> Bool {
        switch dialect {
        case .postgres: action.skip("ATTACH", "PARTITION")
        case .mysql: action.skip("CONVERT", "TABLE")
        case .sqlite, .bigquery: false
        }
    }

    /// The rows of a table are also of another one, and go away with it.
    private mutating func follow(joinOf child: [String], to parent: [String], _ statement: Statement) {
        code.link()
        guard !effects.hasCreated(child) else { return effects.join(child, to: parent) }
        isDestructive = true
        let (child, whole) = (child.joined(separator: ".").forDisplay, parent.joined(separator: ".").forDisplay)
        note(statement, .deletions, "makes \(child), which can be there before the restore, a part of \(whole). It is lost if the other one is.")
        effects.forget(parent)
    }

    /// Whether an action is one of those that a dump can have for a table that it does not create, as `pg_dump --section=post-data`.
    private func keepsData(_ action: TokenCursor) -> Bool {
        var action = action
        let count = action.count
        func isNext(_ words: String...) -> Bool { action.keyword.map(words.contains) ?? false }
        if action.skip("ALTER") {
            if dialect.has(.alterChecks), isNext("CHECK", "CONSTRAINT", "INDEX") { return true }
            _ = action.skip("COLUMN")
            guard !action.name().isEmpty else { return false }
            if action.skip("DROP") { return isNext("DEFAULT", "IDENTITY") || action.skip("NOT", "NULL") }
            if action.skip("ADD") { return isNext("GENERATED") }
            return action.skip("SET") && (isNext("COMPRESSION", "DEFAULT", "STATISTICS", "STORAGE") || action.skip("NOT", "NULL") || action.current?.isSymbol("(") == true)
        }
        switch dialect {
        case .postgres:
            if action.skip("ADD") { return isNext("CONSTRAINT") }
            if action.skip("SET") { return isNext("WITHOUT") || action.current?.isSymbol("(") == true }
            if action.skip("DISABLE") { return isNext("RULE", "TRIGGER") }
            return isNext("CLUSTER", "ENABLE", "FORCE", "OWNER", "REPLICA", "VALIDATE")
        case .mysql:
            if action.skip("ADD") { return isNext("CHECK", "CONSTRAINT", "FOREIGN", "FULLTEXT", "INDEX", "KEY", "PRIMARY", "SPATIAL", "UNIQUE") }
            // Without a comma, more options can follow these.
            if isNext("DISABLE", "ENABLE") { action.advance(); return isNext("KEYS") && count == 2 }
            // Alone, it is one more name of the action before it, as in `DROP PARTITION a, b`.
            return isNext("ALGORITHM", "AUTO_INCREMENT", "LOCK") && count <= 3 || count == 1
        // Their dumps alter nothing.
        case .sqlite, .bigquery: return false
        }
    }

    /// One action of an `ALTER TABLE`, if it takes away values. `pg_dump --clean` drops constraints, defaults and identities, which do not.
    /// - Returns: Whether it is one that drops something.
    private mutating func noteLoss(_ cursor: inout TokenCursor, _ statement: Statement) -> Bool {
        if dialect.has(.partitionActions), cursor.skip("TRUNCATE", "PARTITION") || cursor.skip("DROP", "PARTITION") {
            isDestructive = true
            note(statement, .deletions, "deletes the rows of some of its partitions.")
            return true
        }
        guard cursor.skip("DROP") else { return false }
        let isColumn = cursor.skip("COLUMN") || cursor.skip("ATTRIBUTE")
        guard isColumn || !isOtherThanColumn(cursor) else { return true }
        _ = cursor.skip("IF", "EXISTS")
        guard let name = cursor.name().first else { return false }
        isDestructive = true
        note(statement, .deletions, "deletes the column \(name.forDisplay) with its values.")
        return true
    }

    /// What follows a `DROP` without `COLUMN`.
    private func isOtherThanColumn(_ cursor: TokenCursor) -> Bool {
        var cursor = cursor
        switch dialect {
        // The other words can be the name of a column.
        case .postgres: return cursor.keyword == "CONSTRAINT"
        case .mysql:
            return cursor.skip(anyOf: ["CHECK", "CONSTRAINT", "FOREIGN", "INDEX", "KEY", "PRIMARY"]) || cursor.skip("PERIOD", "FOR") || cursor.skip("SYSTEM", "VERSIONING")
        case .sqlite, .bigquery: return false
        }
    }

    // MARK: Functions

    /// What the file creates that can run by itself later, and what makes it run.
    private mutating func followCode(of statement: Statement) {
        let subject = statement.subject, outline = statement.outline, kind = statement.kind
        if kind != "EVENT TRIGGER", ["ALTER", "CREATE", "DROP"].contains(statement.verb), let trigger = code.takeEventTrigger() {
            isDestructive = true
            add("\(trigger.forDisplay) comes before other definitions, so it runs for each one of the file.", about: .changes, statement)
        }
        if let routine = outline.routine { return code.addRoutine(routine, subject.name) }
        switch (statement.verb, kind) {
        case ("CREATE", "EVENT TRIGGER"): code.addEventTrigger(subject.summary)
        case ("CREATE", "TRIGGER"), ("CREATE", "RULE"):
            if outline.isTruncated || outline.tokens.contains(where: { $0.keyword == "INSERT" }) { code.addTrigger(subject.summary, on: subject.owner.last) }
            guard !effects.hasCreated(subject.owner) else { return }
            note(statement, .code, "adds code to \(subject.owner.joined(separator: ".").forDisplay), a table that can be there before the restore.")
        default:
            guard canCall(statement) else { return }
            let effects = effects
            code.use(outline.names, subject.summary, line: statement.line, isRelation: effects.hasRelation)
        }
    }

    /// Whether the functions that it names can run in the restore. The ones of a view run when something else reads it.
    private func canCall(_ statement: Statement) -> Bool {
        if dialect.has(.storedRoutines), Self.isStored(statement.kind) { return false }
        return switch statement.verb {
        case "CREATE": statement.kind != "LANGUAGE"
        case "ALTER": statement.kind == "DOMAIN" || Self.relationKinds.contains(statement.kind)
        default: Self.verbsThatCall.contains(statement.verb)
        }
    }

    private static let verbsThatCall: Set = [
        "ANALYZE", "CALL", "COPY", "DELETE", "DO", "EXPLAIN", "INSERT", "LOAD", "MERGE", "REPLACE", "SELECT", "SET", "UPDATE", "VALUES", "WITH",
    ]

    private mutating func followCall(_ statement: Statement) {
        guard dialect.has(.callsInDumps), let function = statement.subject.name.last else { return }
        let outline = statement.outline
        switch function {
        case "set_config":
            // The outline does not have the value. `pg_dump` leaves the path empty, and then every name has its schema.
            effects.lookInUnknownPlace()
        case "lo_create", "lo_unlink":
            var object = StatementSubject(outline, dialect: .postgres)
            object.kind = "LARGE OBJECT"
            // `pg_restore --if-exists`: `SELECT pg_catalog.lo_unlink(oid) FROM … WHERE oid = '1'`
            let condition = outline.tokens.suffix(4)
            let isFiltered = condition.count == 4 && condition.map(\.keyword).prefix(2).elementsEqual(["WHERE", "OID"]) && condition[condition.startIndex + 2].isSymbol("=")
            let value = isFiltered && !outline.isTruncated ? condition.last : outline.tokens.last?.isSymbol(")") == true ? outline.firstArgument : nil
            guard let value, value.kind == .string || value.kind == .number else {
                if function == "lo_unlink" { note(statement, .deletions, "deletes large objects, and this app does not know which ones.") }
                return
            }
            object.name = [value.literalText]
            if function == "lo_create" {
                effects.create(object, line: statement.line)
            } else {
                object.verb = "DROP"
                effects.drop(object.name, of: object, line: statement.line)
            }
        default: break
        }
    }

    // MARK: Schemas

    private mutating func followSearchPath(_ statement: Statement) {
        let tokens = statement.outline.tokens
        guard statement.verb == "SET" else {
            if ["ALL", "SEARCH_PATH"].contains(tokens.dropFirst().first?.keyword) { effects.lookInDefaultPlace() }
            return
        }
        guard let change = SettingChange.all(in: statement.outline, dialect: .postgres).first, change.name == "search_path" else { return }
        // `SET LOCAL` ends with a transaction, and nobody follows them.
        guard tokens.dropFirst().first?.keyword != "LOCAL", !statement.outline.isTruncated,
              let start = tokens.firstIndex(where: { $0.isSymbol("=") || $0.keyword == "TO" }) else { return effects.lookInUnknownPlace() }
        let values = tokens[(start + 1)...].filter { !$0.isSymbol(",") }
        if values.count == 1, values[0].keyword == "DEFAULT" { return effects.lookInDefaultPlace() }
        let names = values.compactMap { $0.kind == .string ? $0.literalText : $0.name(in: .postgres) }
        guard names.count == values.count else { return effects.lookInUnknownPlace() }
        if names == ["$user", "public"] { effects.lookInDefaultPlace() } else { effects.look(in: names) }
    }
}
