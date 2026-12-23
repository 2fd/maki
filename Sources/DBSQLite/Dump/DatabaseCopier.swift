import DBCore
import Foundation
import SQLite3

/// Makes a copy with `VACUUM INTO`: SQLite writes it from one instant of the database, and without the rows that were deleted. It goes to a private file
/// first, because SQLite only writes to a path and nobody but this app may choose one.
struct DatabaseCopier {
    private let chosen: Set<String>?
    private let hasRows: Bool
    private let file: DatabaseFile
    private let isImmutable: Bool
    private let interruption: Interruption
    private let folder: PrivateFolder
    private let output: DumpWriter
    private let progress: DumpProgressHandler

    /// - Parameters:
    ///   - chosen: The tables and views of the copy, folded. `nil` for all of them.
    ///   - file: The database, as the session has it open.
    init(_ chosen: Set<String>?, hasRows: Bool, file: DatabaseFile, isImmutable: Bool, interruption: Interruption, folder: PrivateFolder, output: DumpWriter,
         progress: @escaping DumpProgressHandler) {
        self.chosen = chosen
        self.hasRows = hasRows
        self.file = file
        self.isImmutable = isImmutable
        self.interruption = interruption
        self.folder = folder
        self.output = output
        self.progress = progress
    }

    func run() throws -> DumpReport {
        var copy = try vacuum(file.path, role: .copy, isImmutable: isImmutable, into: "copy.db") { handle in
            guard handle.isOpen(file) else { throw DBError.connection("Another file took the place of the database, so there is no copy.") }
        }
        // The database can have changed since somebody chose, so what counts is what the copy has.
        let kept = try change(copy)
        if chosen != nil || !hasRows {
            // Once more, because what was taken away is still in the free pages.
            copy = try vacuum(copy, role: .ownFile, isImmutable: false, into: "chosen.db")
        }
        func report(_ current: String?, _ bytes: Int64) {
            progress(DumpProgress(current: current, completedObjects: current == nil ? kept.count : 0, totalObjects: kept.count, bytes: bytes))
        }
        try FileCopy.write(copy, to: output) { bytes in
            if interruption.reason != nil { throw DBError.cancelled }
            report("Writing the file", bytes)
        }
        report(nil, output.bytes)
        return DumpReport(objects: kept.count, items: nil, bytes: output.bytes, warnings: warnings(about: kept))
    }

    private func warnings(about kept: [Relation]) -> [String] {
        var warnings: [String] = []
        if chosen != nil { warnings.append("Only the chosen tables, with their indexes and triggers, and the chosen views are in the copy. Other tables that they use are not.") }
        if kept.isEmpty { warnings.append("The copy is empty: there is nothing to copy in the database.") }
        let indexes = kept.filter { $0.definition.flatMap(DefinitionText.module).map(["fts3", "fts4", "fts5"].contains) ?? false }.map(\.name)
        if hasRows, !indexes.isEmpty {
            warnings.append("\(indexes.count == 1 ? "A full-text index" : "Full-text indexes") can keep the words of rows that were deleted, and the copy has them too: "
                + "\(quotedList(indexes)). An SQL file does not have them.")
        }
        return warnings
    }

    /// - Parameter check: Of the file that is open, before anything is read.
    /// - Returns: The path of the new file.
    private func vacuum(_ source: String, role: SQLiteHandle.Role, isImmutable: Bool, into name: String, check: (SQLiteHandle) throws -> Void = { _ in }) throws -> String {
        let handle = try SQLiteHandle(path: source, role: role, isImmutable: isImmutable, interruption: interruption)
        try check(handle)
        try handle.limitCache()
        let pages = Int64(try handle.text("PRAGMA page_count") ?? "") ?? 0, free = Int64(try handle.text("PRAGMA freelist_count") ?? "") ?? 0
        try folder.check(space: max(0, pages - free).multipliedReportingOverflow(by: Int64(try handle.text("PRAGMA page_size") ?? "") ?? 0).partialValue)
        let target = folder.path(name)
        interruption.observe { [progress] in
            var status = stat()
            guard stat(target, &status) == 0 else { return }
            progress(DumpProgress(current: "Making a compact copy (\(byteCount(status.st_size)))"))
        }
        defer { interruption.observe(nil) }
        do {
            try handle.run("VACUUM INTO \(target.asLiteral)")
        } catch DBError.server(let error) where error.code == "SQLITE_ERROR" {
            throw DBError.server(error).adding("The database may use something that only its app has. Try a copy in SQL.")
        }
        return target
    }

    // MARK: What goes in it

    private struct Relation {
        let name: String
        let isView: Bool
        /// Of a virtual table.
        var definition: String?
    }

    /// Takes away what nobody chose, or the rows.
    /// - Returns: What stays, without what SQLite and the virtual tables keep for themselves.
    private func change(_ copy: String) throws -> [Relation] {
        // The file is of this app, but its schema is not.
        let handle = try SQLiteHandle(path: copy, role: .ownFile, interruption: interruption)
        guard handle.guardian.install(in: handle.pointer) else { throw DBError.unsupported("This version of SQLite does not let the app check the statements.") }
        SQLiteHandle.set(SQLITE_DBCONFIG_ENABLE_TRIGGER, false, handle.pointer)
        let relations = try relations(handle)
        let kept = relations.filter { chosen?.contains($0.name.folded) ?? true }
        guard chosen != nil || !hasRows else { return kept }

        try handle.run("BEGIN")
        for relation in relations where chosen?.contains(relation.name.folded) == false {
            try handle.run("DROP \(relation.isView ? "VIEW" : "TABLE") \(relation.name.asIdentifier)")
        }
        if !hasRows { for relation in kept where !relation.isView { try empty(relation, handle) } }
        // The statistics have values of the rows, and nobody needs the counters of empty tables.
        for name in ["sqlite_stat1", "sqlite_stat3", "sqlite_stat4"] where try exists(name, handle) { try handle.run("DROP TABLE \(name)") }
        if !hasRows, try exists("sqlite_sequence", handle) { try handle.run("DELETE FROM sqlite_sequence") }
        try handle.run("COMMIT")
        return kept
    }

    private func relations(_ handle: SQLiteHandle) throws -> [Relation] {
        var relations: [Relation] = []
        let sql = """
            SELECT l.name, l.type, s.sql FROM pragma_table_list AS l JOIN sqlite_schema AS s ON s.name = l.name AND s.type IN ('table', 'view') \
            WHERE l.schema = 'main' AND l.type <> 'shadow' ORDER BY s.rowid
            """
        try handle.withLowLimits {
            try handle.run(sql) { row in
                guard case .text(let name) = row.value(0), case .text(let type) = row.value(1), !name.folded.hasPrefix("sqlite_") else { return }
                relations.append(Relation(name: name, isView: type == "view", definition: type == "virtual" ? row.value(2).displayText : nil))
            }
        }
        return relations
    }

    /// Not every virtual table can be emptied, so they are made again.
    private func empty(_ relation: Relation, _ handle: SQLiteHandle) throws {
        guard let definition = relation.definition else { return try handle.run("DELETE FROM \(relation.name.asIdentifier)") }
        try handle.run("DROP TABLE \(relation.name.asIdentifier)")
        handle.guardian.mode = .restore
        defer { handle.guardian.mode = .app }
        try handle.run(definition)
    }

    private func exists(_ name: String, _ handle: SQLiteHandle) throws -> Bool {
        try handle.text("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = \(name.asLiteral)") != nil
    }
}
