import DBAgent
import DBCore
import Foundation

/// What the panel says about the file of a dump or a restore (DMP-13).
struct TransferContent: Sendable, Hashable {
    enum Direction: Sendable, Hashable { case dump, restore }

    struct Fact: Sendable, Hashable {
        let label: String
        let value: String
        /// Such as a path, where each character counts.
        var isCode = false
    }

    /// `DBAgent` does not send longer lists.
    static let maximumListed = 1_000
    /// What the tool adds to the name of a file that is not complete.
    static let partialSuffix = ".partial"

    let direction: Direction
    /// As the kernel gives it, with hidden characters spelled out.
    let path: String
    /// Only for restores.
    let size: Int64?
    let facts: [Fact]
    /// Of the bytes that a restore runs, in hexadecimal.
    let sha256: String?
    /// Some name is not what it seems at first sight.
    let hasHiddenCharacters: Bool
    /// How much of the database it is about.
    let contents: String
    /// As they came. There can be a thousand long names, so each one is spelled out when it is shown.
    let objects: [String]

    /// - Parameter request: never `nil` in a request for approval.
    init(dump request: DumpRequest?, path: String, engine: Engine) {
        direction = .dump
        self.path = path.revealedName
        size = nil
        facts = [Fact(label: "Format", value: request?.format.title ?? "Unknown")]
        sha256 = nil
        objects = request?.objects?.map(\.qualifiedName) ?? []
        hasHiddenCharacters = ([path] + objects).contains(where: \.hasHiddenCharacters)
        let scope = engine.isKeyValue ? "Every key of the database" : request?.objects == nil ? "The whole database" : engine.countOfParts(objects.count)
        // Keys have no structure to choose.
        contents = [scope, engine.isKeyValue ? nil : request?.content.title.lowercased()].compactMap(\.self).joined(separator: ", ")
    }

    init(restore source: RestoreSource, options: RestoreOptions, engine: Engine) {
        direction = .restore
        path = source.path.revealedName
        let inspection = source.contents?.inspection
        size = source.size
        facts = [
            Fact(label: "Format", value: inspection?.format.title ?? "Unknown"),
            Fact(label: "Options", value: options.titles(for: engine, isDestructive: inspection?.isDestructive == true, addsRows: inspection?.addsRows == true).joined(separator: ". ") + "."),
            inspection?.replacement.map { Fact(label: "Effect", value: $0.revealedName) },
            // Last, because the file decides how long it is.
            Fact(label: "From", value: Self.origin(inspection, engine: engine)),
        ].compactMap(\.self)
        sha256 = source.contents?.sha256
        objects = inspection?.objects ?? []
        let texts = [source.path, inspection?.source, inspection?.database, inspection?.replacement].compactMap(\.self) + (inspection?.warnings ?? [])
        hasHiddenCharacters = (texts + objects).contains(where: \.hasHiddenCharacters)
        let count = engine.countOfParts(objects.count)
        let parts = [objects.isEmpty ? nil : objects.count < Self.maximumListed ? count : "\(count) or more", inspection?.items.map(engine.countOfItems)].compactMap(\.self)
        contents = parts.isEmpty ? "The file doesn’t list what it has" : parts.joined(separator: ", ")
    }

    /// A dump keeps this name only until it is complete.
    var hasTemporaryName: Bool { direction == .dump && path.hasSuffix(Self.partialSuffix) }

    /// Where it is heard and not read.
    var shortPath: String { path.count > 80 ? "\(path.prefix(30))…\(path.suffix(49))" : path }

    /// `PostgreSQL 17.5, database “shop”`
    private static func origin(_ inspection: DumpInspection?, engine: Engine) -> String {
        let database = inspection?.database.map { engine.isKeyValue ? "database \($0.revealedName)" : "database “\($0.revealedName)”" }
        let known = [inspection?.source?.revealedName ?? inspection?.engine?.displayName, database].compactMap(\.self)
        return known.isEmpty ? "The file doesn’t say" : known.joined(separator: ", ")
    }
}
