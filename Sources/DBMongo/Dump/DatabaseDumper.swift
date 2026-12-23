import DBCore
import DBLanguage
import Foundation

/// Copies collections to an archive, one after the other. See `CopySurvey` for which ones.
struct DatabaseDumper {
    let request: DumpRequest
    let database: String
    let server: ServerDescription
    let product: MongoProduct
    let output: DumpWriter
    let progress: DumpProgressHandler
    private let operation: MongoLink.Operation
    private let runner: CommandRunner

    /// The instant of the copy, once the server says which one it is.
    private var instant: MongoValue?
    /// Snapshots belong to a session of the server.
    private var session: MongoValue?
    /// Collections that were not read at `instant`.
    private var readLater: [String] = []

    init(_ request: DumpRequest, database: String, server: ServerDescription, product: MongoProduct, output: DumpWriter, operation: MongoLink.Operation,
         progress: @escaping DumpProgressHandler) {
        self.request = request
        self.database = database
        self.server = server
        self.product = product
        self.output = output
        self.operation = operation
        self.progress = progress
        runner = CommandRunner(operation: operation, database: database)
    }

    mutating func run() async throws -> DumpReport {
        progress(DumpProgress(current: "Reading the collections"))
        let version = ServerVersion(buildInfo: try await operation.call(["buildInfo": 1], database: "admin", .first, .harmless),
                                    isGenuine: product.isGenuine)
        var survey = CopySurvey(request, database: database, version: version, isRouter: server.role == .router, operation: operation)
        try await survey.run()
        let items = survey.items
        var writer = try ArchiveWriter(output, serverVersion: version.text, omissions: survey.omissions)
        for item in items { try writer.list(item.collection) }
        try writer.endList()

        let isReplicated = server.role == .router || server.replicaSet != nil
        if server.hasSessions, isReplicated, version.hasSnapshotReads {
            session = ["id": .binary(withUnsafeBytes(of: UUID().uuid) { Data($0) }, subtype: 4)]
        }
        for (index, item) in items.enumerated() {
            report(item.name, completed: index, of: items.count, writer)
            try writer.begin(item.block, in: database)
            if let find = item.find {
                try await copy(item.name, find, to: &writer) { [progress] bytes in
                    progress(DumpProgress(current: item.name, completedObjects: index, totalObjects: items.count, bytes: bytes))
                }
            }
            try writer.end()
        }
        try writer.flush()
        report(nil, completed: items.count, of: items.count, writer)
        var warnings = WarningList()
        for warning in survey.warnings { warnings.append(warning) }
        warnAboutReads(&warnings)
        return DumpReport(objects: items.count, items: writer.documentCount, bytes: writer.bytes, warnings: warnings.all)
    }

    private func report(_ name: String?, completed: Int, of total: Int, _ writer: ArchiveWriter) {
        progress(DumpProgress(current: name, completedObjects: completed, totalObjects: total, bytes: writer.bytes))
    }

    /// Any failure ends the copy: the archive already has the collection in its list, and it would be an empty one.
    private mutating func copy(_ name: String, _ find: MongoDocument, to writer: inout ArchiveWriter, _ progress: (Int64) -> Void) async throws {
        if let session {
            do {
                if try await copyAtInstant(find, session, to: &writer, progress) { return }
                // This server takes the option and does nothing with it.
                self.session = nil
                readLater.append(name)
                return
            } catch let failure as ServerFailure where writer.sectionCount == 0 || failure.isAny(of: ServerFailure.Code.snapshotGone) {
                // Old servers have no snapshots of capped collections, and all of them forget old ones (after 5 minutes, if nobody changed it).
                try writer.restart()
            }
        }
        try await runner.forEachBatch(find) { documents, _ in
            try writer.write(documents)
            progress(writer.bytes)
        }
        readLater.append(name)
    }

    /// - Returns: False when the documents were read, but the server did not say at which instant.
    private mutating func copyAtInstant(_ find: MongoDocument, _ session: MongoValue, to writer: inout ArchiveWriter, _ progress: (Int64) -> Void) async throws -> Bool {
        var find = find
        var concern: MongoDocument = ["level": "snapshot"]
        concern["atClusterTime"] = instant
        find["readConcern"] = .document(concern)
        var instant = instant
        try await runner.forEachBatch(find, session: session) { documents, cursor in
            if instant == nil { instant = cursor["atClusterTime"] }
            try writer.write(documents)
            progress(writer.bytes)
        }
        self.instant = instant
        return instant != nil || writer.sectionCount == 0
    }

    private func warnAboutReads(_ warnings: inout WarningList) {
        guard !readLater.isEmpty else { return }
        if instant == nil {
            warnings.append("The copy is not of one instant: this server cannot give one. "
                + "Changes that were made meanwhile may be in some documents and not in others.")
        } else {
            warnings.append("Not all the copy is of one instant. The server could not give it for \(quotedList(readLater)), "
                + "which may have later changes than the rest.")
        }
    }
}
