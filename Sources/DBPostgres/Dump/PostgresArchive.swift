import DBCore
import DBLanguage
import Foundation
import Synchronization
import System

/// The custom format of `pg_dump`, read without a server.
public enum PostgresArchive {
    /// By its first bytes. The position of `input` stays as it is.
    public static func isArchive(_ input: DumpReader) throws -> Bool {
        try DumpReader(input.file).read(upTo: Format.mark.count) == Format.mark
    }

    /// Whether this Mac has a `pg_restore` that knows how the archive is written. Only its first bytes are read, and what is wrong with them is
    /// a matter of `inspect`. If the tool is too old for a server is known only after connecting to it.
    public static func availability(of input: DumpReader, tools: PostgresTools = PostgresTools()) async -> DumpAvailability {
        guard let format = try? Format(of: input) else { return .available }
        do {
            _ = try await format.findRestorer(in: tools, for: nil)
        } catch DBError.unsupported(let reason) {
            return .unavailable(reason)
        } catch {}
        return .available
    }

    /// What the archive has, by what `pg_restore` says. Its statements are read like the ones of an SQL file, except the rows of the tables:
    /// a restore stops if there is anything else among them. Never runs anything from the file (DMP-7).
    ///
    /// It moves the position of the descriptor, but not the one of `input`.
    /// - Throws: Also when the archive can be read but never restored.
    public static func inspect(_ input: DumpReader, tools: PostgresTools = PostgresTools()) async throws -> DumpInspection {
        let tool = try await Format(of: input).findRestorer(in: tools, for: nil)
        // With the owners and privileges, which a restore can leave out.
        let archive = try await Definitions(of: input, with: tool, in: tools.temporaryFolder)
        defer { withExtendedLifetime(archive) {} }
        let contents = archive.contents, extended = archive.statements.extendedTables.map(\.text)
        var inspection = DumpInspection(format: .postgresCustom, engine: .postgres, source: contents.version.map { "PostgreSQL \($0)" }, database: contents.database,
                                        canReplace: archive.canReplace, addsRows: !archive.rowsAlone.isEmpty || !archive.remote.isEmpty || !extended.isEmpty)
        do {
            let script = try await SQLScriptInspector.inspect(DumpReader(archive.script.file), dialect: .postgres)
            guard script.refusals.isEmpty else {
                throw DBError.unsupported((script.refusals.prefix(5).map(withoutLine) + ["The archive cannot be restored."]).joined(separator: "\n"))
            }
            // The tables that it only fills are also in what it changes, and first, because a long list is cut. It can have the definition of one, for
            // when it is not there.
            var known: Set<String> = []
            let objects = (archive.rowsAlone.map(\.text) + extended + script.dump.objects).filter { known.insert($0).inserted }
            inspection.objects = Array(objects.prefix(maximumObjects))
            inspection.isDestructive = script.dump.isDestructive
            inspection.replacement = script.dump.replacement
            // In an archive, the lines are of a script that nobody saw.
            inspection.warnings = script.dump.warnings.filter { warning in !script.transactionBlockers.contains(where: warning.hasPrefix) }.map(withoutLine)
            inspection.warnings += script.transactionBlockers.map { "\(withoutLine($0)) does not work inside a transaction, so the restore will fail." }
            if objects.count > maximumObjects { inspection.warnings.append("The archive has more than \(maximumObjects) tables. Only the first ones are in the list.") }
        } catch DBError.file(let reason) {
            // For example, it is in an encoding that `pg_restore` knows and this app does not. The worst is what the user has to know.
            inspection.objects = archive.filled.prefix(maximumObjects).map(\.text)
            inspection.isDestructive = true
            inspection.warnings = ["\(AppIdentity.appName) cannot read the statements of the archive, so it does not know what they do. \(reason)"]
        }

        // An archive can have as many of the other ones as it wants, and nobody reads them all.
        let deletions = try await archive.oddDeletions()
        if !deletions.isEmpty {
            inspection.warnings.insert("If the restore replaces what exists, the archive also runs statements about other things: \(deletions.listed()).", at: 0)
        }
        if !extended.isEmpty {
            inspection.warnings.insert("""
                The archive adds tables to \(extended.listed()) and does not create \(extended.count == 1 ? "it" : "them"). The rows of a partition, or of a table \
                that inherits from another one, are also rows of the whole table.
                """, at: 0)
        }
        if !archive.remote.isEmpty {
            inspection.warnings.insert("""
                The archive puts rows in other servers, through \(archive.remote.lazy.map(\.text).listed()). A restore that replaces what exists does not delete \
                the ones that they have.
                """, at: 0)
        }
        if !archive.rowsAlone.isEmpty { inspection.warnings.insert(warning(aboutRowsOf: archive.rowsAlone, canReplace: archive.canReplace), at: 0) }
        if let warning = try await archive.databaseWarning() { inspection.warnings.append(warning) }
        return inspection
    }

    private static let maximumObjects = 50_000

    /// - Parameter canReplace: It has extensions, and one of them could create the tables.
    private static func warning(aboutRowsOf tables: [TableName], canReplace: Bool) -> String {
        let start = "The archive has the rows of \(tables.lazy.map(\.text).listed()) without the definition."
        return canReplace
            ? """
                \(start) If none of its extensions creates them, they are added to the ones that the database already has, also when the restore replaces what \
                exists, and the triggers of the database run for each one.
                """
            : """
                \(start) They are added to the ones that the database already has, so they cannot replace what exists, and the triggers of the database run for \
                each one.
                """
    }

    /// `Line 3: …` and `Lines 3, 5 and 8: …`
    static func withoutLine(_ text: String) -> String {
        guard text.hasPrefix("Line"), let mark = text.range(of: ": ") else { return text }
        return String(text[mark.upperBound...])
    }

    // MARK: Format

    /// The version of the format, which decides what `pg_restore` can read it.
    struct Format {
        static let mark = Data("PGDMP".utf8)
        private static let headerSize = 11
        /// The first release that writes each version from 1.14 on.
        private static let releases = [14: 12, 15: 16, 16: 17]

        private let minor: Int

        init(of input: DumpReader) throws {
            let header = try DumpReader(input.file).read(upTo: Self.headerSize)
            guard header.starts(with: Self.mark) else { throw DBError.file("The file is not an archive of pg_dump.") }
            guard header.count == Self.headerSize else { throw DBError.file("The file is cut: it ends before it should.") }
            // Version in three numbers, sizes of integers and offsets, format: 1 is custom.
            guard header[10] == 1 else { throw DBError.unsupported("Only the custom format of pg_dump can be restored.") }
            minor = header[5] == 1 ? Int(header[6]) : .max
        }

        /// - Parameter release: Of the server.
        func findRestorer(in tools: PostgresTools, for release: PostgresRelease?) async throws -> PostgresTools.Installed {
            // Nobody knows yet who writes it. The tool says so if it cannot read it.
            guard minor <= Self.releases.keys.max() ?? 0 else { return try await tools.find(.restore, for: nil) }
            let needs = Self.releases[minor].map { PostgresRelease($0) }
            return try await tools.find(.restore, for: [needs, release].compactMap { $0 }.max())
        }
    }
}
