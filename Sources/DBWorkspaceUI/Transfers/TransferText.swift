import DBCore
import DBDesign
import DBStore
import Foundation

// The words of dumps and restores. Names come from servers and files, so every hidden character in them is spelled out.

extension Transfer {
    var fileName: String { url.lastPathComponent.revealed(to: 100) }
    private var place: String { "“\(connection.engine.databaseTitle(database).revealed(to: 100))”" }

    /// `“shop”`, `“orders”` or `3 tables of “shop”`
    private var subject: String {
        guard case .dump(let request) = kind, let objects = request.objects else { return place }
        return objects.count == 1 ? "“\(objects[0].name.revealed(to: 100))”" : "\(objects.count.counted(connection.engine.partNoun)) of \(place)"
    }

    var title: String {
        switch phase {
        case .running, .stopping: isRestore ? "Restoring \(fileName) into \(place)" : "Dumping \(subject) to \(fileName)"
        case .finished: isRestore ? "Restored \(fileName) into \(place)" : "Dumped \(subject) to \(fileName)"
        case .stopped: isRestore ? "The restore into \(place) was stopped" : "The dump of \(subject) was stopped"
        case .failed(let failure):
            if failure.isOutcomeUnknown { "The result of the restore into \(place) is unknown" } else { isRestore ? "The restore into \(place) failed" : "The dump of \(subject) failed" }
        }
    }

    var report: DumpReport? {
        switch phase {
        case .finished(let report): report
        case .stopped(let report): report
        case .running, .stopping, .failed: nil
        }
    }

    var warnings: [String] { report?.warnings ?? [] }

    /// The numbers of the end.
    var results: [(label: String, value: String)] {
        guard let report else { return isRunning ? [] : [("Duration", duration.shortText)] }
        let engine = connection.engine
        return [
            engine.isKeyValue ? nil : (engine.partNoun.plural.sentenceCased, report.objects.formatted()),
            report.items.map { (engine.itemNoun.plural.sentenceCased, $0.formatted()) },
            (isRestore ? "Read" : "Size", report.bytes.fileSizeText),
            ("Duration", duration.shortText),
        ].compactMap(\.self)
    }

    /// `12 tables · 3,410 rows · 4.2 MB · 12 s`, or what went wrong.
    var summary: String {
        switch phase {
        case .running:
            let parts = [current, numbers].compactMap(\.self)
            return parts.isEmpty ? "Connecting…" : parts.joined(separator: " · ")
        case .stopping: return isRestore ? "Stopping the restore…" : "Stopping the dump…"
        case .finished(let report), .stopped(.some(let report)):
            let engine = connection.engine
            return [
                report.warnings.isEmpty ? nil : report.warnings.count == 1 ? "1 warning" : "\(report.warnings.count.formatted()) warnings",
                engine.isKeyValue ? nil : report.objects.counted(engine.partNoun), report.items?.counted(engine.itemNoun), report.bytes.fileSizeText, duration.shortText,
            ].compactMap(\.self).joined(separator: " · ")
        case .stopped(nil): return isRestore ? aftermath ?? "" : "The part that was written is deleted."
        case .failed(let failure): return failure.message.revealed(to: 300)
        }
    }

    /// What it is doing: a table, a collection or a phase.
    var current: String? { progress.current?.revealed(to: 60) }

    /// `3 of 12 tables · 1.4 MB of 4.2 MB`
    var numbers: String? {
        let parts = [distance, progress.bytes > 0 ? bytesText : nil].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var bytesText: String {
        guard let total = progress.totalBytes, total > 0 else { return progress.bytes.fileSizeText }
        return "\(min(progress.bytes, total).fileSizeText) of \(total.fileSizeText)"
    }

    /// `3 of 12 tables`
    private var distance: String? {
        let noun = connection.engine.isKeyValue ? connection.engine.itemNoun : connection.engine.partNoun
        guard let total = progress.totalObjects, total > 0 else { return progress.completedObjects > 0 ? progress.completedObjects.counted(noun) : nil }
        return "\(min(progress.completedObjects, total).formatted()) of \(total.counted(noun))"
    }

    /// From 0 to 1. `nil` while nobody knows how much there is.
    var fraction: Double? {
        // The bytes of a file say more than its tables, which can be very different.
        if let total = progress.totalBytes, total > 0 {
            // A file is checked before anything of it is restored, and nobody says how far that is.
            return progress.bytes > 0 ? min(Double(progress.bytes) / Double(total), 1) : nil
        }
        guard let total = progress.totalObjects, total > 0 else { return nil }
        return min(max(Double(progress.completedObjects) / Double(total), 0), 1)
    }

    /// What a restore that did not end well left in the database (DMP-9).
    var aftermath: String? {
        guard isRestore else { return nil }
        switch phase {
        case .running, .stopping, .finished: return nil
        case .failed(let failure) where failure.isOutcomeUnknown: return "Look at what \(place) has before you restore it again."
        case .stopped, .failed: break
        }
        let engine = connection.engine
        if !mayLeaveChanges { return "\(engine.displayName) undid the whole restore, so \(place) is as it was." }
        if engine == .postgres {
            return "PostgreSQL undid the restore, unless the file has statements that do not work inside a transaction. In that case, what it did before is still in \(place)."
        }
        guard hasStarted || report != nil else { return "It ended before it said that anything had changed in \(place)." }
        // It may have been checking the file yet. The error says it, if the server knows more.
        let start = "\(engine.displayName) cannot undo a restore, so anything it changed before is still in \(place)."
        return report == nil ? [start, distance.map { "It had gone through \($0)." }].compactMap(\.self).joined(separator: " ") : start
    }

    /// What stays after something that did not end.
    var consequence: String? {
        switch phase {
        case .running, .stopping, .finished: nil
        case .stopped, .failed:
            isRestore ? aftermath : "Nothing was saved. The part that was written is deleted, and a file that was already there with that name did not change."
        }
    }

    /// A dump that did not end left no file, and the one that has its name now is another one.
    var hasFile: Bool { isRestore || report != nil }
    var fileLabel: String { hasFile ? "File" : "Destination" }

    /// Before the user stops a restore that may leave something.
    var stopWarning: String {
        connection.engine == .postgres ? "PostgreSQL undoes it, unless the file has statements that do not work inside a transaction. In that case, what it already did stays in the database."
            : "\(connection.engine.displayName) cannot undo a restore, so what it already did stays in the database."
    }

    /// Tables that show something older than the restore.
    var staleNote: String? {
        guard staleTabCount > 0 else { return nil }
        return staleTabCount == 1 ? "One open tab has changes that are not saved, so it still shows what was there before the restore."
            : "\(staleTabCount.formatted()) open tabs have changes that are not saved, so they still show what was there before the restore."
    }

    /// For the history, where it also has to be found by the name of a table.
    var historyText: String {
        let place = "“\(connection.engine.databaseTitle(database))”", file = url.lastPathComponent
        switch kind {
        case .restore(_, let options): return "Restore \(file) into \(place)\(options.replacesExisting ? ", replacing what exists" : "")"
        case .dump(let request):
            let names = request.objects.map { objects in ": " + objects.prefix(200).map(\.qualifiedName).joined(separator: ", ") + (objects.count > 200 ? "…" : "") } ?? ""
            let content = request.content == .structureAndData ? "" : ", \(request.content.title.lowercased())"
            return "Dump \(place) to \(file)\(content)\(names)"
        }
    }
}

extension HistoryEntry {
    /// The file of a restore, or of a dump that ended well. After any other dump, a file with its name is another one. It may be gone by now.
    var fileToShow: URL? {
        guard let file, kind == .restore || status == .succeeded else { return nil }
        return URL(filePath: file.path, directoryHint: .notDirectory)
    }
}

extension RestoreDraft {
    /// What happens to what exists if the user does not choose to replace it. The file can do it by itself, as the ones of `mysqldump` do.
    var withoutReplacing: String {
        switch connection.engine {
        case .redis: "Without it, the keys that exist stay as they are."
        case .mongodb: "Without it, the documents are added to the collections that exist."
        case .postgres, .mysql, .memcached:
            if dropsByItself {
                "Without it, only what the file itself drops or changes is replaced." + (addsRows ? " Other rows are added to the ones that the tables already have." : "")
            } else {
                addsRows ? "Without it, the rows are added to the ones that the tables already have." : "Without it, the restore fails if a name is taken."
            }
        }
    }

    /// The same for a file that cannot replace anything else, so there is nothing to choose.
    var effectOnWhatExists: String {
        if dropsByItself { return "It replaces only what the file itself drops or changes." + (addsRows ? " Other rows are added to the ones that the tables already have." : "") }
        return addsRows ? "The rows are added to the ones that the tables already have." : "The file drops nothing, so the restore fails if a name is taken."
    }
}

extension DumpInspection {
    /// A restore that fails or stops leaves nothing (DMP-9). PostgreSQL promises it, unless the file has statements that do not work inside
    /// a transaction, and then there are warnings about them.
    func isAllOrNothing(in engine: Engine) -> Bool { engine == .postgres && warnings.isEmpty }
}

extension DumpFormat {
    var title: String {
        switch self {
        case .postgresCustom: "PostgreSQL custom"
        case .sql: "SQL"
        case .mongoArchive: "MongoDB archive"
        case .redisKeys: "Redis keys"
        }
    }

    /// Who can read it (DMP-2).
    func explanation(for engine: Engine) -> String {
        switch self {
        case .postgresCustom: "Compressed. Restore it here or with pg_restore."
        case .sql: "Text that you can read and edit. Restore it here or with \(engine == .mysql ? "mysql" : "psql")."
        case .mongoArchive: "With indexes and options. Restore it here or with mongorestore --archive."
        case .redisKeys: "The value and the expiration of each key. Only this app restores it."
        }
    }
}

extension DumpContent {
    var title: String {
        switch self {
        case .structureAndData: "Structure and data"
        case .structureOnly: "Structure only"
        case .dataOnly: "Data only"
        }
    }
}

extension Engine {
    /// The parts of a dump. In SQL some are views.
    var partNoun: (singular: String, plural: String) { self == .mongodb ? ("collection", "collections") : ("object", "objects") }
    var itemNoun: (singular: String, plural: String) {
        switch self {
        case .postgres, .mysql: ("row", "rows")
        case .mongodb: ("document", "documents")
        case .redis, .memcached: ("key", "keys")
        }
    }
}

extension Int64 {
    /// `4.2 MB`, as the Finder says it.
    var fileSizeText: String { Swift.max(self, 0).formatted(.byteCount(style: .file)) }
}

extension String {
    /// The start of a text in one line, with every hidden character spelled out. For what a file or a server says: its length and its
    /// characters can be anything.
    func revealed(to count: Int) -> String {
        let start = unicodeScalars.prefix(count)
        let line = String(start).split(whereSeparator: \.isNewline).joined(separator: " ")
        return HiddenCharacters.reveal(line).text + (start.endIndex < unicodeScalars.endIndex ? "…" : "")
    }

    /// The first command in quotes of an explanation, such as `brew install postgresql@17`, to copy it.
    var quotedCommand: String? {
        let quoted = matches(of: /[“`"]([^“”`"\n]{3,200})[”`"]/).map { String($0.output.1) }
        return quoted.first { text in ["brew ", "sudo ", "port "].contains(where: text.hasPrefix) }
    }
}
