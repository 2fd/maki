import DBCore
import Foundation

/// The archives of `mongodump --archive`, read without a server. `MongoSession` makes and restores them.
public enum MongoArchive {
    /// How many bytes `recognizes` needs.
    public static let signatureLength = ArchiveFormat.magic.count

    /// Whether a file that starts this way is one. A compressed archive is not: it starts like any other file of gzip.
    public static func recognizes(_ start: Data) -> Bool { ArchiveReader.recognizes([UInt8](start)) }

    /// What the archive says that it has. Only its start is read: a restore checks the rest before it changes anything.
    /// - Throws: `DBError` when it could not be restored: it is damaged, compressed, or has several databases.
    public static func inspect(_ input: DumpReader) throws -> DumpInspection {
        let archive = try ArchiveReader(input)
        let plan = try RestorePlan(archive)
        let version = archive.serverVersion.prefix(40).filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".-+ ".contains($0)) }
        var warnings = plan.omissions.warnings + plan.warnings
        if !plan.undefined.isEmpty {
            warnings.append("The archive does not have all the options and indexes of \(quotedList(plan.undefined)). A restore keeps the ones that the database has, "
                + "or goes on without them.")
        }
        if !plan.expiring.isEmpty {
            warnings.append("The archive makes the server delete old documents by itself, some time after the date that they have in a field: \(shortList(plan.expiring)). "
                + "In a collection that already exists, a restore does not add these indexes unless it replaces it.")
        }
        return DumpInspection(format: .mongoArchive, engine: .mongodb, source: version.isEmpty ? nil : "MongoDB \(version)", database: plan.database,
                              objects: plan.items.compactMap { $0?.name }, warnings: warnings)
    }
}
