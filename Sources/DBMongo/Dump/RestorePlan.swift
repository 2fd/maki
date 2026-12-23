import DBCore
import DBLanguage

/// What of an archive goes to a database, and what does not. It is decided from the list of collections, before touching anything.
struct RestorePlan: Sendable {
    struct Item: Sendable {
        let collection: ArchivedCollection
        let kind: CollectionShape.Kind
        var name: String { collection.name }

        /// Read again each time: all of them at once could take too much memory.
        func definition() throws -> CollectionDefinition? { try CollectionDefinition(of: collection) }
    }

    /// They have users, settings and history of the server, not data of applications.
    private static let serverDatabases: Set<String> = ["admin", "config", "local"]
    static let storedFunctions = "system.js"

    /// `nil` when the archive has no collections.
    let database: String?
    /// By the position of the collection in the archive. `nil` for what is not restored.
    let items: [Item?]
    let warnings: [String]
    /// What is not in the archive.
    let omissions: Omissions
    /// The collections that it does not define, or not whole.
    let undefined: [String]
    /// What the server will delete by itself, as `“users” (createdAt, after 0 seconds)`.
    let expiring: [String]

    init(_ archive: ArchiveReader) throws {
        let databases = Set(archive.collections.map { ExactName($0.database) }).subtracting([ExactName("")])
        let own = databases.filter { !Self.serverDatabases.contains($0.text) }, candidates = own.isEmpty ? databases : own
        guard candidates.count <= 1 else {
            throw DBError.unsupported("The archive has \(candidates.count) databases, and only one can be restored at a time: "
                + "\(quotedList(candidates.map(\.text).sorted())). Make an archive of one of them with “mongodump --db”, or restore this one with “mongorestore”.")
        }
        let database = candidates.first
        self.database = database?.text

        var warnings: [String] = [], skipped: [String] = [], hasUsers = false, hasChanges = false, scripts: [String] = []
        var encrypted: [String] = [], undefined: [String] = [], expiring: [String] = []
        if archive.formatVersion != ArchiveFormat.version {
            warnings.append("The archive has another version of the format (“\(archive.formatVersion.prefix(20))”) than the one that this app knows, "
                + "\(ArchiveFormat.version).")
        }
        items = try archive.collections.map { collection in
            guard ExactName(collection.database) == database else {
                // `mongodump --oplog` puts it outside of any database.
                if collection.database.isEmpty { hasChanges = true }
                return nil
            }
            // Names cannot have this character. `mongodump --dumpDbUsersAndRoles` takes advantage of it.
            guard !collection.name.contains("$"), collection.name != "system.users", collection.name != "system.roles" else {
                hasUsers = true
                return nil
            }
            guard !collection.name.hasPrefix("system.") || collection.name == Self.storedFunctions else {
                skipped.append(collection.name)
                return nil
            }
            let definition = try CollectionDefinition(of: collection)
            // The server keeps what it needs to search an encrypted collection in others with this prefix, and nobody else may change them:
            // https://www.mongodb.com/docs/manual/core/queryable-encryption/fundamentals/manage-collections/
            guard definition?.isEncrypted != true, !collection.name.hasPrefix("enxcol_.") else {
                encrypted.append(collection.name)
                return nil
            }
            let isTimeSeries = collection.type == ArchivedCollection.timeSeries
            let kind = definition?.kind ?? (isTimeSeries ? .timeSeries : .collection)
            guard definition != nil || kind != .timeSeries && collection.type != ArchivedCollection.view else {
                throw ArchiveFormat.damaged("“\(collection.name)” is a \(kind == .timeSeries ? "time series" : "view") without a definition")
            }
            if definition?.isComplete != true, collection.name != Self.storedFunctions { undefined.append(collection.name) }
            var runsCode = collection.name == Self.storedFunctions
            definition?.forEachText { text, isName in
                if isName, text == "$function" || text == "$accumulator" || text == "$where" { runsCode = true }
            }
            if runsCode { scripts.append(collection.name) }
            for expiration in definition?.expirations ?? [] { expiring.append("“\(collection.name)” (\(expiration.text))") }
            return Item(collection: collection, kind: kind)
        }

        let ignored = databases.subtracting(candidates)
        if !ignored.isEmpty {
            let names = quotedList(ignored.map(\.text).sorted())
            warnings.append("Users, roles and settings of the server are not restored: the databases \(names) of the archive.")
        }
        if hasUsers { warnings.append("The users and roles of the archive are not restored.") }
        if hasChanges {
            warnings.append("The archive has the changes that were made during the copy (oplog), and they are not applied: "
                + "the collections may not be of the same instant.")
        }
        if !skipped.isEmpty { warnings.append("Collections that belong to the server are not restored: \(quotedList(skipped)).") }
        if !encrypted.isEmpty {
            warnings.append("Not restored, because servers refuse the documents of a copy with Queryable Encryption: \(quotedList(encrypted)).")
        }
        if !scripts.isEmpty { warnings.append("It brings JavaScript code that the server can run: \(quotedList(scripts)).") }
        self.warnings = warnings
        self.undefined = undefined
        self.expiring = expiring
        omissions = archive.omissions
    }

    /// Positions of the views, with each one after the views that it reads.
    func viewOrder() throws -> [Int] {
        let views = items.indices.filter { items[$0]?.kind == .view }
        let positions = Dictionary(views.map { (ExactName(items[$0]?.name ?? ""), $0) }) { first, _ in first }
        var missing: [Int: Int] = [:], readers: [Int: [Int]] = [:]
        for view in views {
            // Any text in the pipeline that is the name of a view counts. A mistake only changes the order.
            var sources: Set<Int> = []
            try items[view]?.definition()?.forEachText { text, isName in
                if !isName, let source = positions[ExactName(text)], source != view { sources.insert(source) }
            }
            missing[view] = sources.count
            for source in sources { readers[source, default: []].append(view) }
        }
        var order = views.filter { missing[$0] == 0 }, next = 0
        while next < order.count {
            for reader in readers[order[next]] ?? [] {
                missing[reader, default: 0] -= 1
                if missing[reader] == 0 { order.append(reader) }
            }
            next += 1
        }
        // The rest read each other in a circle. The server will say it better.
        return order + views.filter { (missing[$0] ?? 0) > 0 }
    }
}
