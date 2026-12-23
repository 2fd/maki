import DBCore
import Foundation

extension RedisSession: DumpingSession {
    public func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.format == .redisKeys else { throw DBError.unsupported("Redis has its own format of dump, and no other.") }
        guard request.objects == nil else { throw DBError.unsupported("Redis has keys, not tables. A dump always has all the keys of the database.") }
        guard request.content == .structureAndData else {
            throw DBError.unsupported("Redis has no structure apart from its data. A dump always has whole keys.")
        }
        // No timeout: a dump takes as long as it needs (CLI-7).
        return try await perform(timeout: nil) { session in try await session.dumpKeys(to: output, progress) }
    }

    private func dumpKeys(to output: DumpWriter, _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await onOneLink { link in
            let header = RedisDumpHeader(product: serverInfo.product, serverVersion: serverInfo.version, database: database, isClusterNode: isCluster)
            var dumper = try KeyDumper(link, header: header, output: output, maximumIdlePages: maximumIdlePages, progress: progress)
            return try await dumper.run()
        }
    }

    /// Cancelling it after the first key was sent does not throw: what is in place stays, and the report says how much it is.
    public func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                        progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard inspection.format == .redisKeys else { throw DBError.unsupported("Only a dump of Redis can be restored into Redis.") }
        guard !purpose.isReadOnly else { throw DBError.unsupported("This session is read-only.") }
        return try await perform(timeout: nil) { session in
            // Before anything is written, whoever inspected the file.
            let summary = try await RedisDumpFile.check(input, progress: progress)
            return try await session.restoreKeys(of: summary, from: input, replaces: options.replacesExisting, progress)
        }
    }

    private func restoreKeys(of summary: RedisDumpFile.Summary, from input: DumpReader, replaces: Bool,
                             _ progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        try await onOneLink { link in
            var restorer = KeyRestorer(link, summary: summary, server: serverInfo, replaces: replaces, progress: progress)
            return try await restorer.run(input)
        }
    }
}
