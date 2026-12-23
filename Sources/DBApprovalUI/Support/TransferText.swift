import DBCore
import DBDesign
import Foundation

// The words of dumps and restores. Names come from requesters and files, so each one has to show every character that it has.

extension String {
    private var isPlain: Bool { utf8.allSatisfy { (0x20...0x7E).contains($0) } }
    var hasHiddenCharacters: Bool { !isPlain && revealedName != self }

    /// In one line, with every hidden character spelled out: line breaks and tabs too, because a name can have them.
    var revealedName: String {
        guard !isPlain else { return self }
        return HiddenCharacters.reveal(self).text.unicodeScalars.reduce(into: "") { text, scalar in
            switch scalar {
            case "\n": text += "⟨U+000A⟩"
            case "\r": text += "⟨U+000D⟩"
            case "\t": text += "⟨U+0009⟩"
            default: text.unicodeScalars.append(scalar)
            }
        }
    }

    /// For the screen only. Folders with Hebrew or Arabic names would swap places, so each one is laid out by itself.
    var withFoldersInOrder: String {
        guard unicodeScalars.contains(where: \.isRightToLeft) else { return self }
        return split(separator: "/", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "\u{2068}\($0)\u{2069}" }.joined(separator: "/")
    }
}

private extension Unicode.Scalar {
    var isRightToLeft: Bool {
        switch value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}

extension DumpFormat {
    var title: String {
        switch self {
        case .postgresCustom: "PostgreSQL custom"
        case .sql: "SQL"
        case .mongoArchive: "MongoDB archive"
        case .redisKeys: "Redis keys"
        case .sqliteDatabase: "SQLite database"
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

extension RestoreOptions {
    /// The owners are only a matter of SQL.
    /// - Parameter isDestructive: the file drops or changes things by itself, as the ones of `mysqldump` do, whatever the options say.
    /// - Parameter addsRows: the file has rows for tables that it does not create.
    func titles(for engine: Engine, isDestructive: Bool, addsRows: Bool) -> [String] {
        var titles = [replacesExisting ? "Replaces what already exists" : isDestructive ? "Replaces only what the file itself drops or changes" : "Doesn’t replace what already exists"]
        // To replace what a file only fills, the app empties the table first in some engines.
        if addsRows, !replacesExisting || !engine.emptiesFilledTables { titles.append("Adds rows to the ones that the tables already have") }
        if engine.hasOwners { titles.append(skipsOwnership ? "Leaves out owners and permissions" : "Restores owners and permissions") }
        return titles
    }
}

extension Engine {
    /// `3 objects`. In SQL some are views.
    func countOfParts(_ count: Int) -> String {
        let noun = self == .mongodb ? "collection" : "object"
        return count == 1 ? "1 \(noun)" : "\(count.formatted()) \(noun)s"
    }

    /// `3 rows`
    func countOfItems(_ count: Int) -> String {
        let noun = switch self {
        case .postgres, .mysql, .sqlite, .bigquery: "row"
        case .mongodb: "document"
        case .redis, .memcached: "key"
        }
        return count == 1 ? "1 \(noun)" : "\(count.formatted()) \(noun)s"
    }
}

extension Int64 {
    /// `4.2 MB`, as the Finder says it.
    var fileSizeText: String { Swift.max(self, 0).formatted(.byteCount(style: .file)) }
}
