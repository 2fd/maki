import DBCore

/// What a script takes away from what the database already has, what it puts back, and the tables that it only fills. In bounded memory.
///
/// Functions are compared by name, without their arguments.
struct ScriptEffects {
    /// Where the server looks for a name that does not say its schema, or its database in MySQL.
    private struct Place {
        var id = ""
        /// It is in the first place of several where it exists, so what a `DROP` finds can be in another one than what a `CREATE` makes.
        var isOneOfSeveral = false
    }

    private struct Loss {
        let summary: String
        let line: Int
        let kind: String
        let order: Int
        /// The file creates it later. It counts until `forgetAll`, so it has the number of them until then.
        var returned: Int?
        /// MySQL: what is there in the end is a view.
        var isReplacedByView = false
        var canReturn = true
    }

    private struct Creation {
        let kind: String
        /// It was not there before.
        let isNew: Bool
        let rollbacks: Int
        var hasRows = false
        /// Tables that are not of the file and have its rows too, because it is a partition of them or inherits from them.
        var parents: [[String]] = []
    }

    private struct Names {
        var first: [String] = []
        var count = 0
        private static let maximum = 20

        mutating func add(_ name: String) {
            count += 1
            if first.count < Self.maximum { first.append(name.forDisplay) }
        }

        /// `a, b and 3 more`
        var text: String { (first + (count > first.count ? ["\(count - first.count) more"] : [])).listed }
        var isOne: Bool { count == 1 }
    }

    let dialect: SQLDialect
    private var place = Place()
    private var losses: [String: Loss] = [:]
    /// The first statement that puts something in the place of what the database can have, by its kind and name.
    private var replaced: [String: (summary: String, line: Int)] = [:]
    /// The functions and the like that the file creates.
    private var made: Set<String> = []
    /// How many there are of each weight. Each one has the maximum for itself, so nothing makes a table be left out.
    private var lossesByWeight = [0, 0, 0]
    private var hasMoreLosses = false
    /// The tables and views of the file, by the name without its kind.
    private var creations: [String: Creation] = [:]
    private var emptied: Set<String> = []
    private var filled: Set<String> = []
    /// They get rows, but are not created before, or are created only if they are missing.
    private var missing = Names(), uncertain = Names()
    /// It has rows for a view, or for a table of another server.
    private var fillsOthers = false
    private var rollbacks = 0
    private var unknownPlaces = 0

    /// More than any real database has. Without a limit, a file could fill the memory with names.
    private static let maximum = 50_000, maximumParents = 32
    /// What `OR REPLACE` can change without a `DROP`. `pg_dump` writes it for a language.
    private static let replaceable: Set = ["AGGREGATE", "EVENT", "FUNCTION", "PACKAGE", "PACKAGE BODY", "PROCEDURE", "RULE", "SEQUENCE", "TRIGGER", "VIEW"]

    init(dialect: SQLDialect) { self.dialect = dialect }

    var addsRows: Bool { fillsOthers || missing.count + uncertain.count > 0 }

    // MARK: Statements

    mutating func create(_ subject: StatementSubject, line: Int) {
        // A restore keeps nothing of a temporary table.
        guard !subject.isTemporary, !isUnreadable(subject.name + subject.owner) else { return }
        let isRelation = Self.relations.contains(subject.kind), key = key(of: subject.name, subject)
        var isReplaced = false
        for kind in dialect.has(.tablesForViews) && isRelation ? ["TABLE", "VIEW"] : [subject.kind] {
            guard var loss = losses[kind + key], loss.canReturn else { continue }
            loss.returned = rollbacks
            loss.isReplacedByView = kind == "TABLE" && subject.kind == "VIEW"
            losses[kind + key] = loss
            isReplaced = true
        }
        if Self.replaceable.contains(subject.kind) {
            let id = subject.kind + key
            if subject.replaces, !isReplaced, !made.contains(id), creations[key] == nil, replaced[id] == nil, replaced.count < Self.maximum {
                replaced[id] = (subject.summary, line)
            }
            if !isRelation, made.count < Self.maximum { made.insert(id) }
        }
        guard isRelation, creations.count < Self.maximum || creations[key] != nil else { return }
        let isNew = !(subject.isConditional || subject.replaces) || isReplaced || isNew(key)
        creations[key] = Creation(kind: subject.kind, isNew: isNew, rollbacks: rollbacks)
    }

    /// - Returns: Whether it takes away something that the file did not create.
    @discardableResult
    mutating func drop(_ name: [String], of subject: StatementSubject, line: Int) -> Bool {
        guard !subject.isTemporary else { return false }
        let key = key(of: name, subject)
        let isRelation = Self.relations.contains(subject.kind), wasNew = isRelation && isNew(key)
        if isRelation { creations[key] = nil }
        losses[subject.kind + key]?.returned = nil
        // `pg_dump --clean` puts an empty view in the place of one before it drops it.
        replaced[subject.kind + key] = nil
        made.remove(subject.kind + key)
        guard !wasNew else { return false }
        guard losses[subject.kind + key] == nil else { return true }
        guard lossesByWeight[Self.weight(subject.kind)] < Self.maximum else {
            hasMoreLosses = true
            return true
        }
        lossesByWeight[Self.weight(subject.kind)] += 1
        losses[subject.kind + key] = Loss(summary: subject.summary(of: name).forDisplay, line: line, kind: subject.kind, order: losses.count,
                                          canReturn: name.count > 1 || !place.isOneOfSeveral || !usesPlace(subject))
        return true
    }

    /// - Returns: Whether it can have rows that are not of the file.
    mutating func empty(_ name: [String]) -> Bool {
        let key = key(of: name)
        guard !hasOnlyItsRows(key) else { return false }
        if emptied.count < Self.maximum { emptied.insert(key) }
        return true
    }

    /// MySQL: the tables whose rows a `TRUNCATE` of this one deletes too, because it is one with `UNION = (…)`.
    func joined(with name: [String]) -> [String] { dialect.has(.mergeTables) ? creations[key(of: name)]?.parents.map { $0.joined(separator: ".") } ?? [] : [] }

    /// - Returns: The kind of what the file created, if its rows go somewhere else, as the ones of a view.
    mutating func fill(_ name: [String]) -> String? {
        let key = key(of: name)
        if let creation = creations[key], creation.kind != "TABLE" {
            fillsOthers = true
            return creation.kind
        }
        if creations[key]?.hasRows == false {
            creations[key]?.hasRows = true
            for parent in creations[key]?.parents ?? [] { addRows(to: parent) }
        }
        addRows(to: name)
        return nil
    }

    /// The rows of a table are also of another one from now on.
    mutating func join(_ child: [String], to parent: [String]) {
        let key = self.key(of: child), parentKey = self.key(of: parent)
        guard let creation = creations[key], key != parentKey, !parent.isEmpty else { return }
        for parent in isNew(parentKey) ? creations[parentKey]?.parents ?? [] : [parent] {
            let isFull = creations[key]?.parents.count ?? 0 >= Self.maximumParents
            // Without a place to remember it, it counts as if the rows were already there.
            if creation.hasRows || isFull { addRows(to: parent) }
            if !isFull { creations[key]?.parents.append(parent) }
        }
    }

    private mutating func addRows(to name: [String]) {
        let key = key(of: name)
        guard !name.isEmpty, !hasOnlyItsRows(key), !emptied.contains(key), filled.count < Self.maximum, filled.insert(key).inserted else { return }
        if creations[key]?.rollbacks == rollbacks { uncertain.add(name.joined(separator: ".")) } else { missing.add(name.joined(separator: ".")) }
    }

    /// Whether the file created it, and it was not there before.
    func hasCreated(_ name: [String]) -> Bool { isNew(key(of: name)) }

    /// Whether a table or view of the file has this name.
    func hasRelation(_ name: [String]) -> Bool { creations[key(of: name)] != nil }

    /// It has another name from now on, or the rows of something else.
    mutating func forget(_ name: [String]) {
        let key = key(of: name)
        creations[key] = nil
        for kind in Self.relations { losses[kind + key]?.returned = nil }
    }

    /// What the file did until now can be undone from some point on, and also the schema that it chose.
    mutating func rollBack() {
        forgetAll()
        lookInUnknownPlace()
    }

    /// What the file created can be under other names.
    mutating func forgetAll() { rollbacks += 1 }

    // MARK: Names

    /// `SET search_path = a, b`, or `USE a`.
    mutating func look(in names: [String]) {
        // Postgres looks there anyway.
        let names = names.filter { !dialect.has(.searchPath) || $0 != "pg_catalog" }
        guard names.count <= 8 else { return lookInUnknownPlace() }
        place = Place(id: names.map(shortened).joined(separator: "\u{0}"), isOneOfSeveral: names.count != 1)
    }

    mutating func lookInDefaultPlace() { place = Place() }

    mutating func lookInUnknownPlace() {
        unknownPlaces += 1
        place = Place(id: "\u{0}\(unknownPlaces)", isOneOfSeveral: true)
    }

    /// `U&"!0061" UESCAPE '!'` is `a`, and without the end is another name.
    private func isUnreadable(_ name: [String]) -> Bool { dialect.has(.unicodeNames) && name.contains { $0.lowercased().hasPrefix("u&\"") } }

    private func isNew(_ key: String) -> Bool { creations[key].map { $0.isNew && $0.rollbacks == rollbacks } ?? false }

    private func hasOnlyItsRows(_ key: String) -> Bool { isNew(key) && creations[key]?.kind == "TABLE" }

    private func usesPlace(_ subject: StatementSubject) -> Bool { !Self.placeless.contains(subject.kind) && subject.owner.count < 2 }

    /// Two names with the same one are the same for the server.
    private func key(of name: [String], _ subject: StatementSubject? = nil) -> String {
        if let subject, Self.placeless.contains(subject.kind) { return "\u{1}" + name.suffix(3).map(shortened).joined(separator: "\u{1}") }
        guard let subject, !subject.owner.isEmpty else { return qualified(name) }
        // The index is in the schema of its table, and only `DROP INDEX` can say it.
        if subject.kind == "INDEX", dialect.has(.indexesInSchemas) { return qualified(subject.owner.suffix(2).dropLast() + name.suffix(1)) }
        return qualified(subject.owner) + "\u{1}" + name.suffix(1).map(shortened).joined()
    }

    private func qualified(_ name: [String]) -> String {
        let schema = name.count > 1 ? shortened(name[name.count - 2]) : place.id
        return "\u{1}\(schema)\u{1}\(name.last.map(shortened) ?? "")"
    }

    /// Postgres cuts a long name, and MySQL does not accept it.
    private func shortened(_ name: String) -> String {
        let limit = dialect.longestName
        guard name.utf8.count > limit else { return name }
        var end = name.utf8.index(name.startIndex, offsetBy: limit)
        while end.samePosition(in: name.unicodeScalars) == nil { end = name.utf8.index(before: end) }
        return String(name[..<end])
    }

    private static let relations: Set = ["TABLE", "VIEW", "MATERIALIZED VIEW", "FOREIGN TABLE"]
    /// They belong to the whole database.
    private static let placeless: Set = [
        "ACCESS METHOD", "CAST", "EVENT TRIGGER", "EXTENSION", "FOREIGN DATA WRAPPER", "LANGUAGE", "LARGE OBJECT", "PUBLICATION", "SERVER",
        "SUBSCRIPTION", "TRANSFORM", "USER MAPPING",
    ]

    // MARK: Results

    func addWarnings(to warnings: inout ScriptWarnings) {
        if hasMoreLosses {
            warnings.add("The file deletes more than \(Self.maximum) things, so this app does not know if it creates all of them again.", about: .losses, line: nil)
        }
        // What has rows first, so that nothing pushes it out.
        let gone = losses.values.filter { $0.returned != rollbacks }.sorted { (Self.weight($0.kind), $0.order) < (Self.weight($1.kind), $1.order) }
        for loss in gone {
            let sentence = loss.canReturn ? "deletes it, and the file does not create it again."
                : "does not say the schema, so it can delete one that the file does not create again."
            warnings.add("\(loss.summary) \(sentence)", about: .losses, line: loss.line)
        }
        for (summary, line) in replaced.values.sorted(by: { ($0.line, $0.summary) < ($1.line, $1.summary) }) {
            warnings.add("\(summary.forDisplay) replaces the one that the database has, if there is one.", about: .changes, line: line)
        }
        if missing.count > 0 {
            warnings.add("""
                The file has rows for \(missing.text) but does not create \(missing.isOne ? "it" : "them"). They are added to the ones that the \
                \(missing.isOne ? "table already has, and its" : "tables already have, and their") triggers run.
                """, about: .addedRows, line: nil)
        }
        if uncertain.count > 0 {
            warnings.add("""
                The file creates \(uncertain.text) only if \(uncertain.isOne ? "it does" : "they do") not exist. If \(uncertain.isOne ? "it does" : "they do"), \
                the rows are added to the ones that the \(uncertain.isOne ? "table already has, and its" : "tables already have, and their") triggers run.
                """, about: .addedRows, line: nil)
        }
    }

    /// How much it matters: 0 is the most.
    private static func weight(_ kind: String) -> Int {
        switch kind {
        case "TABLE": 0
        case "MATERIALIZED VIEW", "SEQUENCE", "LARGE OBJECT", "VIEW", "FOREIGN TABLE": 1
        default: 2
        }
    }

    /// `Drops and creates again 6 tables, 2 views and 3 other things.`
    var replacement: String? {
        let returned = losses.values.filter { $0.returned == rollbacks }
        guard !returned.isEmpty else { return nil }
        let counted = [("TABLE", "table"), ("VIEW", "view"), ("MATERIALIZED VIEW", "materialized view"), ("SEQUENCE", "sequence"), ("FUNCTION", "function")]
        let same = returned.filter { !$0.isReplacedByView }
        var parts = counted.map { kind, name in (same.count { $0.kind == kind }, name) }
        parts.append((same.count - parts.reduce(0) { $0 + $1.0 }, "other thing"))
        let list = parts.filter { $0.0 > 0 }.map { "\($0) \($1)\($0 == 1 ? "" : "s")" }.listed
        var views = Names()
        for loss in returned.sorted(by: { $0.order < $1.order }) where loss.isReplacedByView { views.add(String(loss.summary.dropFirst("DROP TABLE ".count))) }
        // `mysqldump` writes it for each view, in case that there is a table with its name.
        let exchange = views.isOne ? "If the database has a table named \(views.text), a view takes its place."
            : "If the database has tables named \(views.text), views take their place."
        return [list.isEmpty ? nil : "Drops and creates again \(list).", views.count == 0 ? nil : exchange].compactMap(\.self).joined(separator: " ")
    }
}

extension [String] {
    /// `a, b and c`
    fileprivate var listed: String { count < 2 ? joined() : dropLast().joined(separator: ", ") + " and " + self[count - 1] }
}
