import DBCore
import SQLite3

/// Keeps the triggers of the database from running while an SQL file fills its tables. The rows of a copy already have what the triggers did when somebody
/// wrote them, so they would do it twice.
///
/// Only for rows of real tables: the ones of a view go wherever its triggers say. And only until the file makes a trigger, which a copy does after the rows:
/// whoever writes one before counts on it.
struct QuietTriggers {
    private let handle: SQLiteHandle
    private var isOff = false
    private var fileHasTriggers = false
    /// The triggers of each table that gets rows, by its folded name. Empty when there is nothing to keep quiet.
    private var known: [String: [SQLiteTrigger]] = [:]
    private var silenced: [String: (table: String, triggers: [SQLiteTrigger])] = [:]

    init(_ handle: SQLiteHandle) { self.handle = handle }

    /// Before an `INSERT` in this table.
    mutating func silence(for table: String) throws {
        let name = table.folded
        guard !fileHasTriggers else { return turn(off: false) }
        if known[name] == nil {
            let triggers = try triggers(of: table)
            known[name] = triggers
            if !triggers.isEmpty { silenced[name] = (table, triggers) }
        }
        turn(off: known[name]?.isEmpty == false)
    }

    /// Before anything else, which can also change the tables that exist.
    mutating func allow() {
        turn(off: false)
        known = [:]
    }

    /// The file made one.
    mutating func expectThoseOfTheFile() { fileHasTriggers = true }

    /// Before emptying a table, until the next `silence` or `allow`.
    mutating func silenceAll() { turn(off: true) }

    private mutating func turn(off: Bool) {
        guard off != isOff else { return }
        SQLiteHandle.set(SQLITE_DBCONFIG_ENABLE_TRIGGER, !off, handle.pointer)
        isOff = off
    }

    private func triggers(of table: String) throws -> [SQLiteTrigger] {
        guard try handle.text("SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND lower(name) = lower(\(table.asLiteral))") != nil else { return [] }
        var triggers: [SQLiteTrigger] = []
        try handle.run("SELECT name, tbl_name, sql FROM main.sqlite_schema WHERE type = 'trigger' AND lower(tbl_name) = lower(\(table.asLiteral))") { row in
            if let trigger = SQLiteTrigger((0..<3).map(row.value)) { triggers.append(trigger) }
        }
        return triggers
    }

    // MARK: After the last statement

    /// What the triggers keep in tables that did not come with the file, such as totals or a full-text index, is now of other rows.
    /// - Parameters:
    ///   - filled: The tables that the file made or filled, folded.
    ///   - emptied: The ones whose rows went away before.
    func warnings(filled: Set<String>, emptied: Set<String>) throws -> [String] {
        guard !silenced.isEmpty else { return [] }
        var others: [String: String] = [:]
        try handle.run("SELECT name FROM main.sqlite_schema WHERE type = 'table'") { row in
            guard let name = row.value(0).displayText, !filled.contains(name.folded), !name.folded.hasPrefix("sqlite_") else { return }
            others[name.folded] = name
        }
        var tables: [String] = [], stale: Set<String> = []
        for (name, (table, triggers)) in silenced {
            let missed = triggers.filter { $0.actsOnInsert || ($0.event == .delete && emptied.contains(name)) }
            let reached = missed.reduce(into: Set<String>()) { $0.formUnion($1.names) }.intersection(others.keys)
            guard !reached.isEmpty else { continue }
            tables.append(table)
            stale.formUnion(reached)
        }
        guard !tables.isEmpty else { return [] }
        return ["The triggers of \(quotedList(tables.sorted())) did not run, because the rows of a copy already have what they did. They also write in tables that are not in the "
            + "file, which may not match the restored rows: \(quotedList(stale.compactMap { others[$0] }.sorted()))."]
    }
}
