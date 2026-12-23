import DBCore
import DBLanguage

/// Dumps and restores with the archive of `mongodump`. See `ArchiveFormat`.
extension MongoSession: DumpingSession {
    public func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.format == .mongoArchive else { throw DBError.unsupported("MongoDB databases are copied to an archive of mongodump.") }
        guard product != .dataFederation else {
            throw DBError.unsupported("\(product.rawValue) cannot be copied: it has no indexes nor options of its own, and charges for all that it reads. "
                + "Copy the database from the cluster that has it.")
        }
        let database = database, product = product, server = await link.server
        return try await link.run { operation in
            var dumper = DatabaseDumper(request, database: database, server: server, product: product, output: output, operation: operation, progress: progress)
            return try await dumper.run()
        }
    }

    public func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                        progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard inspection.format == .mongoArchive else { throw DBError.unsupported("Only an archive of mongodump can be restored in MongoDB.") }
        guard !purpose.isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        guard product != .dataFederation else { throw DBError.unsupported("\(product.rawValue) only reads. Restore the archive in a cluster.") }
        let database = database, product = product, isRouter = await link.server.role == .router
        return try await link.run { operation in
            var restorer = try ArchiveRestorer(input, into: database, product: product, isRouter: isRouter, options: options, operation: operation, progress: progress)
            return try await restorer.run()
        }
    }
}
