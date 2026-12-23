import DBCore
import Foundation

/// A table, in the bytes that the archive has. Its text can be in any encoding, and two names that look the same can be different.
struct TableName: Hashable, Sendable {
    let schema: [UInt8], name: [UInt8]

    init(schema: [UInt8], name: [UInt8]) { (self.schema, self.name) = (schema, name) }
    init(schema: String, name: String) { self.init(schema: Array(schema.utf8), name: Array(name.utf8)) }

    /// For people.
    var text: String { "\(String(decoding: schema, as: UTF8.self)).\(String(decoding: name, as: UTF8.self))".forDisplay(limit: 160) }
}

/// Where the rows of an archive go. The list of `pg_restore` has the name of each entry, and any program can write one in which the statement
/// that fills the table has another one. So this comes from the file itself.
struct ArchiveRows: Sendable {
    struct Entry: Sendable {
        /// What it calls itself.
        let table: TableName
        /// What its `COPY` says. With `INSERT`, nobody knows until they are read, so a restore stops if they have another one.
        let target: TableName
    }

    private(set) var entries: [Entry] = []
    /// What the first entry has in the place of a `COPY`, if it is something else.
    private(set) var oddStatement: Data?

    /// - Parameter contents: What `pg_restore` read of the same file.
    init(of input: DumpReader, _ contents: ArchiveContents) throws {
        do {
            try read(ArchiveScanner(input))
        } catch is ArchiveScanner.UnknownFormat {
            // The tool could read it, so its format is newer than this app. Then only the names that can be read in one way are good.
            oddStatement = nil
            entries = try contents.tables.map { entry in
                guard let table = entry.table else {
                    throw DBError.unsupported("""
                        \(AppIdentity.appName) does not know the format of this archive, and cannot tell which table “\(entry.text.forDisplay(limit: 160))” is. \
                        Make the dump again as SQL.
                        """)
                }
                return Entry(table: table, target: table)
            }
        }
    }

    /// They can run for the rows. `pg_dump` writes them after all of them.
    static let codeKinds: Set = ["EVENT TRIGGER", "RULE", "TRIGGER"]

    // MARK: Table of contents

    /// From the one of PostgreSQL 8.0 to the one of 16, 17 and 18.
    private static let versions = 10...16
    /// Longer than any `COPY`: a table has 1600 columns at most.
    private static let maximumStatement = 1 << 20

    private mutating func read(_ scanner: ArchiveScanner) throws {
        var scanner = scanner
        guard try scanner.bytes(PostgresArchive.Format.mark.count) == Array(PostgresArchive.Format.mark), try scanner.byte() == 1 else { throw ArchiveScanner.UnknownFormat() }
        let minor = Int(try scanner.byte())
        _ = try scanner.byte()
        // The size of its numbers.
        guard Self.versions.contains(minor), try scanner.byte() == 4 else { throw ArchiveScanner.UnknownFormat() }
        let positionSize = Int(try scanner.byte())
        _ = try scanner.byte()
        // Compression, and seven numbers with the date.
        if minor >= 15 { _ = try scanner.byte() } else { _ = try scanner.number() }
        for _ in 0..<7 { _ = try scanner.number() }
        // Database, version of the server and version of the tool.
        for _ in 0..<3 { _ = try scanner.skipString() }

        var hasSearchPath = false, needsSearchPath: TableName?, code: String?
        for index in 0..<max(0, Int(try scanner.number())) {
            if index.isMultiple(of: 1024), Task.isCancelled { throw DBError.cancelled }
            _ = try scanner.number()
            let hasRows = try scanner.number() != 0
            for _ in 0..<2 { _ = try scanner.skipString() }
            let name = try scanner.string(), kind = try scanner.string()
            if minor >= 11 { _ = try scanner.number() }
            let definition = try scanner.string()
            _ = try scanner.skipString()
            let copy = try scanner.string(upTo: Self.maximumStatement), schema = try scanner.string()
            // Tablespace and access method.
            for _ in 0..<(minor >= 14 ? 2 : 1) { _ = try scanner.skipString() }
            if minor >= 16 { _ = try scanner.number() }
            // Owner, and whether it has OIDs.
            for _ in 0..<2 { _ = try scanner.skipString() }
            // What it depends on.
            while try scanner.skipString() {}
            try scanner.skip(1 + positionSize)

            if kind == Array("SEARCHPATH".utf8) { hasSearchPath = true }
            let words = String(decoding: kind, as: UTF8.self)
            if Self.codeKinds.contains(words) { code = code ?? "\(words) \(String(decoding: name, as: UTF8.self).forDisplay(limit: 160))" }
            guard hasRows, kind == Array("TABLE DATA".utf8) else { continue }
            guard entries.count < ArchiveContents.maximumTables else { throw ArchiveContents.tooManyTables }
            let table = TableName(schema: schema, name: name)
            // Here, so that nobody has to say yes to it first. What does not say its kind stops the restore later.
            if let code {
                throw DBError.unsupported("""
                    The archive has \(code) before the rows of \(table.text), so it could change them or send them to another table. That is not allowed in a \
                    restore.
                    """)
            }
            guard !copy.isEmpty else {
                entries.append(Entry(table: table, target: Self.root(in: definition) ?? table))
                continue
            }
            guard let rows = RowStatement(Data(copy), hasStandardStrings: true) else {
                oddStatement = oddStatement ?? Data(copy)
                continue
            }
            let target = TableName(schema: rows.schema ?? schema, name: rows.name)
            if rows.schema == nil { needsSearchPath = needsSearchPath ?? target }
            entries.append(Entry(table: table, target: target))
        }
        // Without one, which is how it was before 2018, the tool goes to the schema of each entry. With one, a name alone can be of any schema.
        if hasSearchPath, let table = needsSearchPath {
            throw DBError.unsupported("""
                The archive has rows for \(String(decoding: table.name, as: UTF8.self).forDisplay(limit: 160)) and does not say its schema, so they could go to \
                another table. That is not allowed in a restore.
                """)
        }
    }

    /// The whole table that gets the rows of a partition, by the comment that `pg_dump` writes.
    private static func root(in definition: [UInt8]) -> TableName? {
        let mark = Array("-- load via partition root ".utf8)
        guard definition.starts(with: mark), let written = WrittenName(Data(definition.dropFirst(mark.count))), let schema = written.schema else { return nil }
        return TableName(schema: schema, name: written.name)
    }
}

/// Reads the numbers and strings at the start of an archive, in the way of `pg_restore`.
private struct ArchiveScanner {
    struct UnknownFormat: Error {}

    private let input: DumpReader
    private var buffer: [UInt8] = [], index = 0

    init(_ input: DumpReader) throws { self.input = try DumpReader(input.file) }

    mutating func byte() throws -> UInt8 {
        if index == buffer.count {
            (buffer, index) = (Array(try input.read(upTo: 1 << 18)), 0)
            guard !buffer.isEmpty else { throw UnknownFormat() }
        }
        defer { index += 1 }
        return buffer[index]
    }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            bytes.append(try byte())
            let part = buffer[index...].prefix(count - bytes.count)
            bytes += part
            index += part.count
        }
        return bytes
    }

    mutating func skip(_ count: Int) throws {
        let rest = count - (buffer.count - index)
        guard rest > 0 else { return index += count }
        guard rest <= input.size - input.offset else { throw UnknownFormat() }
        input.seek(to: input.offset + Int64(rest))
        (buffer, index) = ([], 0)
    }

    /// A byte for the sign, and four from the lowest.
    mutating func number() throws -> Int32 {
        let isNegative = try byte() != 0
        var bits = UInt32(0)
        for place in 0..<4 { bits |= UInt32(try byte()) << (8 * place) }
        let number = Int32(bitPattern: bits)
        return isNegative ? 0 &- number : number
    }

    /// Empty also if there is none. The tool reads it up to a zero.
    /// - Parameter limit: The rest is lost. No name is this long.
    mutating func string(upTo limit: Int = 1024) throws -> [UInt8] {
        let count = Int(try number())
        guard count > 0 else { return [] }
        let bytes = try bytes(min(count, limit))
        try skip(count - bytes.count)
        return Array(bytes.prefix { $0 != 0 })
    }

    /// - Returns: False if there is none, which is how a list of them ends.
    mutating func skipString() throws -> Bool {
        let count = Int(try number())
        if count > 0 { try skip(count) }
        return count >= 0
    }
}
