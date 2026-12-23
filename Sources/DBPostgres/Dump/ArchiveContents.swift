import DBCore
import Foundation

/// The table of contents of an archive, by what `pg_restore --list` says.
struct ArchiveContents: Sendable {
    /// More than any real database. Without a limit, a file could fill the memory with names.
    static let maximumTables = 200_000
    private static let maximumPropertyEntries = 1000

    private(set) var database: String?
    private(set) var version: String?
    /// The entries with rows.
    private(set) var tables: [TableEntry] = []
    private(set) var hasExtensions = false
    /// What it has of the database itself. Only a restore that creates the database would use it.
    private(set) var hasDatabaseComment = false, hasDatabasePrivileges = false
    /// The numbers of the entries with its settings.
    private(set) var databaseProperties: [Int32] = []

    /// Entries, one in each line, for `--use-list`.
    struct Numbers {
        /// The ones that have something else than rows.
        var definitions = Data()
        var rows = Data()
    }

    private var lines = LineReader()
    private var numbers = Numbers()

    mutating func add(_ data: Data) {
        var complete: [String] = []
        lines.add(data) { complete.append($0) }
        for line in complete { read(line) }
    }

    /// Only the new ones, because an archive can have any number of them.
    mutating func takeNumbers() -> Numbers {
        defer { numbers = Numbers() }
        return numbers
    }

    static let tooManyTables = DBError.unsupported("The archive has more than \(maximumTables) tables, which is the most that this app reads.")

    func checkSize() throws(DBError) {
        guard tables.count < Self.maximumTables else { throw Self.tooManyTables }
    }

    private mutating func read(_ line: String) {
        guard !line.hasPrefix(";") else { return readHeader(line) }
        // “5; 0 16385 TABLE DATA public users ana”: number, OID of its catalog and its own one, kind, schema, name and owner.
        let parts = line.split(separator: " ", maxSplits: 3)
        guard parts.count == 4, parts[0].hasSuffix(";"), let number = Int32(parts[0].dropLast()) else { return }
        let entry = parts[3], line = Data("\(number)\n".utf8)
        // Without a catalog, because `TABLE DATA` can also be a table of a schema called `DATA`.
        if parts[1] == "0", let table = entry.after("TABLE DATA ") {
            if tables.count < Self.maximumTables { tables.append(TableEntry(table)) }
            return numbers.rows.append(line)
        }
        guard !entry.hasPrefix("BLOBS ") else { return numbers.rows.append(line) }
        numbers.definitions.append(line)
        if entry.hasPrefix("EXTENSION ") {
            hasExtensions = true
        } else if entry.hasPrefix("DATABASE PROPERTIES "), databaseProperties.count < Self.maximumPropertyEntries {
            databaseProperties.append(number)
        } else if entry.hasPrefix("COMMENT - DATABASE ") {
            hasDatabaseComment = true
        } else if entry.hasPrefix("ACL - DATABASE ") {
            hasDatabasePrivileges = true
        }
    }

    private mutating func readHeader(_ line: String) {
        let parts = line.dropFirst().split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return }
        switch parts[0] {
        case "dbname": database = database ?? parts[1].forDisplay(limit: 128)
        case "Dumped from database version": version = version ?? parts[1].split(separator: " ").first?.forDisplay(limit: 40)
        default: break
        }
    }
}

/// `public users ana`: a schema, a name and an owner. Nothing says where each one ends if they have spaces.
struct TableEntry: Sendable {
    /// A name has 63 bytes at most, and one that is not UTF-8 grows when it is read.
    private static let maximumLength = 600

    let text: String

    init(_ text: some StringProtocol) { self.text = String(decoding: text.utf8.prefix(Self.maximumLength + 1), as: UTF8.self) }

    /// `nil` if it can be more than one.
    var table: TableName? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, text.utf8.count <= Self.maximumLength, !text.contains("\u{FFFD}") else { return nil }
        return TableName(schema: String(parts[0]), name: String(parts[1]))
    }
}

extension Collection<String> {
    /// `a, b and c`, or `a, b, c and 7 more`. The names have to be ready to be shown.
    func listed(limit: Int = 10) -> String {
        let shown = prefix(limit) + (count > limit ? ["\(count - limit) more"] : [])
        guard let last = shown.last, shown.count > 1 else { return shown.first ?? "" }
        return "\(shown.dropLast().joined(separator: ", ")) and \(last)"
    }
}
