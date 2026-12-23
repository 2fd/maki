import DBCore

/// Dumps and restores with SQL files, the ones of `mysqldump` and `mysql`.
extension MySQLSession: DumpingSession {
    public func dump(_ request: DumpRequest, to output: DumpWriter, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard request.format == .sql else { throw DBError.unsupported("MySQL databases are copied to an SQL file.") }
        return try await withWholeSession { database in
            var dumper = DatabaseDumper(request, database: database, session: self, serverVersion: link.greeting.serverVersion,
                                        isMariaDB: isMariaDB, output: output, progress: progress)
            return try await dumper.run()
        }
    }

    public func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions,
                        progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard inspection.format == .sql else { throw DBError.unsupported("Only an SQL file can be restored in MySQL.") }
        if let engine = inspection.engine, engine != .mysql { throw DBError.unsupported("The file is for \(engine.displayName), not for MySQL.") }
        guard !purpose.isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        return try await withWholeSession { database in
            var restorer = ScriptRestorer(input, into: database, session: self, totalObjects: inspection.objects.count, options: options, progress: progress)
            return try await restorer.run()
        }
    }

    private var isMariaDB: Bool { serverInfo.product == "MariaDB" }

    /// Nothing else runs meanwhile, and nothing of what `body` leaves in the connection stays.
    private func withWholeSession(_ body: (_ database: String) async throws -> DumpReport) async throws -> DumpReport {
        try await exclusively {
            try await ensureConnected()
            let database = try DumpPlan.checkDatabase(currentDatabase)
            do {
                let report = try await body(database)
                await startOver()
                return report
            } catch {
                await startOver()
                throw error
            }
        }
    }

    /// The limits that a server has for the queries of people would cut a large table. Servers without these settings are fine.
    func liftTimeLimits() async throws {
        for setting in [isMariaDB ? "max_statement_time = 0" : "max_execution_time = 0", "net_read_timeout = 86400", "net_write_timeout = 86400"] {
            do { _ = try await send("SET SESSION \(setting)", .introspection) } catch DBError.server {}
        }
    }
}
