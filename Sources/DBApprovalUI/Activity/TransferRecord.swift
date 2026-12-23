import DBAgent
import DBCore
import DBStore
import Foundation

/// How the log keeps a dump or a restore (DMP-12).
struct TransferRecord {
    private static let maximumNames = 200

    /// In words, with the names that somebody may search for.
    let summary: String
    /// `nil` when the request had no file.
    let file: HistoryFile?
    let details: ActivityDetails.Transfer

    /// - Parameter place: the database, as the user knows it. `nil` when the request ended before it was known.
    init(dump request: DumpRequest?, of place: String?, path: String, transfer: AgentTransfer?) {
        // The tool renames the file after the app said that it is complete, so the kernel never told this name.
        let finalPath = path.hasSuffix(TransferContent.partialSuffix) ? String(path.dropLast(TransferContent.partialSuffix.count)) : path
        var summary = "Dump" + (place.map { " “\($0)”" } ?? "") + (path.isEmpty ? "" : " to \(Self.name(of: finalPath))")
        if let content = request?.content, content != .structureAndData { summary += ", \(content.title.lowercased())" }
        if let objects = request?.objects {
            summary += ": \(objects.prefix(Self.maximumNames).map(\.qualifiedName).joined(separator: ", "))\(objects.count > Self.maximumNames ? "…" : "")"
        }
        self.summary = summary
        file = path.isEmpty ? nil : HistoryFile(path: transfer == nil ? path : finalPath, bytes: transfer?.bytes)
        // Keys have no structure to choose.
        let content = request?.format == .redisKeys ? nil : request?.content
        details = .init(format: request?.format, content: content, objects: transfer?.objects, warnings: Self.redacted(transfer?.warnings))
    }

    init(restore source: RestoreSource, into place: String?, options: RestoreOptions, transfer: AgentTransfer?) {
        summary = "Restore" + (source.path.isEmpty ? "" : " \(Self.name(of: source.path))") + (place.map { " into “\($0)”" } ?? "") + (options.replacesExisting ? ", replacing what already exists" : "")
        file = source.path.isEmpty ? nil : HistoryFile(path: source.path, bytes: source.size)
        let inspection = source.contents?.inspection
        details = .init(format: inspection?.format, options: options, isDestructive: inspection?.isDestructive, addsRows: inspection?.addsRows, source: Self.redacted(inspection?.source.map { [$0] }).first,
                        sha256: source.contents?.sha256, objects: transfer?.objects, warnings: Self.redacted(transfer?.warnings))
    }

    private static func name(of path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }

    /// Tools and servers quote the statements that did not work, a file can say anything, and the store does not look into the details.
    static func redacted(_ warnings: [String]?) -> [String] { (warnings ?? []).map { StatementRedactor.redact($0, engine: nil).statement } }
}

// MARK: For the user

extension ActivityItem {
    /// The file may be gone by now. A dump that did not end left none.
    var fileToShow: URL? {
        guard let file = entry.file, kind == .restore || entry.status == .succeeded else { return nil }
        return URL(filePath: file.path, directoryHint: .notDirectory)
    }

    /// What was approved or refused, for a dump or a restore.
    var transferFacts: [TransferContent.Fact] {
        guard kind == .dump || kind == .restore else { return [] }
        let facts: [(String, String?)] = [
            ("File", entry.file?.path.revealedName),
            ("Size", entry.file?.bytes?.fileSizeText),
            ("Format", transfer?.format?.title),
            ("Contents", transfer?.content?.title),
            ("From", transfer?.source?.revealedName),
            ("Options", transfer?.options.map {
                $0.titles(for: entry.engine ?? .postgres, isDestructive: transfer?.isDestructive == true, addsRows: transfer?.addsRows == true).joined(separator: ". ") + "."
            }),
            ("SHA-256", transfer?.sha256),
        ]
        return facts.compactMap { label, value in value.map { .init(label: label, value: $0, isCode: ["File", "SHA-256"].contains(label)) } }
    }

    /// `12 objects, 3,410 rows`
    var result: String? {
        let engine = entry.engine ?? .postgres
        let parts = switch kind {
        case .query, .schema: [entry.rowCount.map { $0 == 1 ? "1 row" : "\($0.formatted()) rows" }]
        case .dump, .restore: [engine.isKeyValue ? nil : transfer?.objects.map(engine.countOfParts), entry.rowCount.map(engine.countOfItems)]
        }
        let known = parts.compactMap(\.self)
        return known.isEmpty ? nil : known.joined(separator: ", ")
    }
}
