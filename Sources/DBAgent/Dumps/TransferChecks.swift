import DBCore

/// The rules of dumps and restores that need nothing but the request, the connection and what the file says.
enum TransferChecks {
    private static let maximumListed = 1_000, maximumWarnings = 50, maximumText = 1_000

    /// The user has to know where a restore writes, so it is never left to the server.
    static func database(for job: AgentJob, on connection: ConnectionConfig) throws(Refusal) -> String {
        if let reason = connection.engine.missingDumpsReason { throw .blocked(.unsupported, reason) }
        guard connection.hasDatabases else {
            guard job.database == nil else { throw .blocked(.unsupported, RequestChecks.hint(aboutDatabasesOf: connection)) }
            return connection.onlyDatabaseName ?? ""
        }
        if let database = job.database ?? connection.database, !database.isEmpty { return database }
        guard connection.engine == .redis else { throw .blocked(.malformedRequest, "This connection has no default database. Choose one with --database.") }
        return "0"
    }

    /// `DumpProviding` always connects to the database of the connection. It opens the session as one of an agent, so whoever opens it checks and
    /// chooses the login: `agentCredentials` have to stay here (D13).
    static func config(_ connection: ConnectionConfig, database: String?) -> ConnectionConfig {
        var config = connection
        guard connection.hasDatabases else { return config }
        config.database = database
        // MongoDB looks for the user in the database of the connection, unless another option says where. With SRV, that option can also
        // come from DNS.
        if config.engine == .mongodb, database != connection.database, !config.usesSRV, !config.options.keys.contains(where: { $0.lowercased() == "authsource" }) {
            config.options["authSource"] = connection.database.flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
        }
        return config
    }

    // MARK: Dumps

    static func dump(format: DumpFormat?, objects: [String]?, content: DumpContent, of connection: ConnectionConfig, database: String) throws(Refusal) -> DumpRequest {
        let engine = connection.engine, formats = connection.dumpFormats
        guard let format = format ?? formats.first, formats.contains(format) else {
            let known = formats.map(\.commandName).joined(separator: " or ")
            throw .blocked(.unsupported, "\(connection.serviceKind.displayName) has no dumps with that format. Its format is \(known).")
        }
        guard engine != .redis || (objects == nil && content == .structureAndData) else {
            throw .blocked(.unsupported, "Redis has keys, not tables. Its dump always has all of them.")
        }
        var references: [ObjectRef] = []
        for name in objects ?? [] {
            var reference = try RequestChecks.reference(to: name, engine: engine)
            if engine == .mysql, let schema = reference.schema {
                guard schema == database else {
                    throw .blocked(.malformedRequest, "A dump has the tables of one database. Choose it with --database, and write the tables without it.")
                }
                reference.schema = nil
            }
            if !references.contains(reference) { references.append(reference) }
        }
        return DumpRequest(format: format, objects: objects == nil ? nil : references, content: content)
    }

    static func assess(_ dump: DumpRequest) -> StatementAssessment {
        let data = dump.content == .structureOnly ? "the structure, without the data" : dump.objects == nil ? "all the data of the database" : "all the data of these objects"
        return StatementAssessment(kind: .read, statementCount: 1, warnings: [
            StatementWarning(severity: .caution, message: "The file will have \(data). Whoever asked for it can read it."),
        ])
    }

    // MARK: Restores

    static func check(_ inspection: DumpInspection, _ options: RestoreOptions, for connection: ConnectionConfig) throws(Refusal) {
        let engine = connection.engine, formats = connection.dumpFormats
        guard inspection.engine == nil || inspection.engine == engine, formats.contains(inspection.format) else {
            let service = connection.serviceKind.displayName
            // Of the right engine, and a service that cannot take a database file.
            guard inspection.format != .sqliteDatabase || engine != .sqlite else {
                throw .blocked(.invalidFile, "The file is a SQLite database, and \(service) only takes SQL. Dump the file with “--format sql” first.")
            }
            let origin = inspection.engine?.displayName ?? Engine.allCases.first { DumpFormat.supported(by: $0).contains(inspection.format) }?.displayName ?? "another engine"
            throw .blocked(.invalidFile, "The file is a dump of \(origin), and this connection is \(service).")
        }
        // The restore would refuse it too, but after an approval that was good for nothing.
        guard !options.replacesExisting || inspection.canReplace else {
            throw .blocked(.unsupported, "The file drops nothing, so it cannot replace what exists. It can be restored without --replace-existing: "
                + (inspection.addsRows ? "then its rows are added to the ones that the tables already have." : "then it fails if a name is taken."))
        }
    }

    /// It has everything that the inspection found, so whoever shows the assessment does not have to add it.
    static func assess(_ inspection: DumpInspection, _ options: RestoreOptions) -> StatementAssessment {
        var warnings: [StatementWarning] = []
        if inspection.isDestructive { warnings.append(StatementWarning(severity: .danger, message: "The file deletes or changes data that is already there.")) }
        if options.replacesExisting { warnings.append(StatementWarning(severity: .danger, message: "Replaces what the database already has.")) }
        warnings.append(StatementWarning(severity: .caution, message: "Runs everything in the file, not only what \(AppIdentity.appName) can list."))
        if inspection.engine == nil { warnings.append(StatementWarning(severity: .caution, message: "The file does not say which engine it is for.")) }
        warnings += shortened(inspection).warnings.map { StatementWarning(severity: .caution, message: $0) }
        if !options.skipsOwnership { warnings.append(StatementWarning(severity: .info, message: "Restores the owners and the permissions too.")) }
        return StatementAssessment(kind: .write, statementCount: 1, isDestructive: inspection.isDestructive || options.replacesExisting, warnings: warnings, action: .delete)
    }

    // MARK: Sizes

    /// The file decides how long all of this is.
    static func shortened(_ inspection: DumpInspection) -> DumpInspection {
        var short = inspection
        short.source = inspection.source.map(cut)
        short.database = inspection.database.map(cut)
        short.replacement = inspection.replacement.map(cut)
        short.objects = inspection.objects.prefix(maximumListed).map(cut)
        short.warnings = inspection.warnings.prefix(maximumWarnings).map(cut)
        if inspection.warnings.count > maximumWarnings { short.warnings.append("\(inspection.warnings.count - maximumWarnings) more warnings are not listed.") }
        if inspection.objects.count > maximumListed { short.warnings.append("\(inspection.objects.count - maximumListed) more objects are not listed.") }
        return short
    }

    static func shortened(_ progress: DumpProgress) -> DumpProgress {
        var short = progress
        short.current = progress.current.map { UntrustedText.singleLine($0, limit: 200) }
        return short
    }

    private static func cut(_ text: String) -> String {
        let kept = text.unicodeScalars.prefix(maximumText)
        return kept.endIndex == text.endIndex ? text : String(kept) + "…"
    }
}

extension DumpFormat {
    /// What `--format` calls it, and the output of the tool.
    var commandName: String {
        switch self {
        case .postgresCustom: "custom"
        case .sql: "sql"
        case .mongoArchive: "archive"
        case .redisKeys: "redisdump"
        case .sqliteDatabase: "db"
        }
    }
}
