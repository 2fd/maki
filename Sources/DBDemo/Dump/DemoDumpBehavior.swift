import DBCore

/// Work of `DemoDumpProvider` that `DemoDumpBehavior` can break.
public enum DemoDumpOperation: String, Sendable, Hashable, CaseIterable {
    case dump, inspect, restore
}

/// How the demo dumps and restores go, to produce progress, warning and error states.
public struct DemoDumpBehavior: Sendable, Hashable {
    /// Wait after each progress report, and before an inspection.
    public var stepDelay: Duration
    /// Dumps and restores stay at half of the work until the task is cancelled, for a progress state that does not move.
    public var stopsHalfway: Bool
    /// Thrown at half of the work, so a dump that fails leaves a part of the file written.
    public var failures: [DemoDumpOperation: DBError]
    /// Engines that cannot dump or restore, with what is missing and how to get it.
    public var unavailable: [Engine: String]
    /// What every report says that was left out.
    public var warnings: [String]
    /// What every file says about itself, whatever it has. `nil` looks at the file.
    public var inspection: DumpInspection?

    public init(stepDelay: Duration = .zero, stopsHalfway: Bool = false, failures: [DemoDumpOperation: DBError] = [:], unavailable: [Engine: String] = [:],
                warnings: [String] = [], inspection: DumpInspection? = nil) {
        self.stepDelay = stepDelay
        self.stopsHalfway = stopsHalfway
        self.failures = failures
        self.unavailable = unavailable
        self.warnings = warnings
        self.inspection = inspection
    }

    /// `pg_dump` is not installed. The other engines work.
    public static let withoutPostgresTools = DemoDumpBehavior(unavailable: [
        .postgres: "This server is PostgreSQL 17 and there is no pg_dump 17 or later on this Mac. Install it with “brew install postgresql@17”.",
    ])

    /// Every file is a PostgreSQL one that drops what it finds.
    public static let destructiveFile = DemoDumpBehavior(inspection: DemoData.destructiveInspection)

    /// Every file has commands of `psql`, so nobody gets to restore it (DMP-10).
    public static let refusedFile = DemoDumpBehavior(
        failures: [.inspect: DemoData.refusal, .restore: DemoData.refusal],
        inspection: DemoData.refusedInspection)
}

extension DemoData {
    /// What a normal dump of the demo data says. `engine` only matters for SQL, the format that several share.
    public static func inspection(of format: DumpFormat, engine: Engine = .postgres) -> DumpInspection { contents(of: format, engine: engine).inspection }

    /// The others have no SQL files.
    private static func sqlOrigin(_ engine: Engine) -> Engine {
        switch engine {
        case .mysql: .mysql
        case .sqlite: .sqlite
        case .postgres, .bigquery, .redis, .memcached, .mongodb: .postgres
        }
    }

    static func contents(of format: DumpFormat, engine: Engine = .postgres) -> DemoDumpContents {
        let source: Engine = switch format {
        case .postgresCustom: .postgres
        case .sql: sqlOrigin(engine)
        case .mongoArchive: .mongodb
        case .redisKeys: .redis
        case .sqliteDatabase: .sqlite
        }
        // Only a wrong selection of objects can fail.
        return try! DemoDumpContents(DumpRequest(format: format), engine: source)
    }

    // The texts are the ones of `SQLScriptInspector`, and a test compares them: a demo that says more than the app would hide what it lacks.

    /// An SQL file from `pg_dump --clean`, edited by hand afterwards.
    public static let destructiveInspection = edited(isDestructive: true, warnings: [
        "Line 912: DELETE FROM public.orders is not usual in a dump.",
        "Line 1340: CREATE INDEX orders_by_day does not work inside a transaction. If the restore fails, part of it will stay.",
    ], replacement: "Drops and creates again 4 tables, 1 view and 1 materialized view.")

    /// An SQL file with commands that `psql` would run on this Mac.
    public static let refusedInspection = edited(isDestructive: false, warnings: refusals)

    private static let refusals = ["Line 1204: \\!", "Line 1205: \\copy"].map { "\($0) is a command for psql or mysql, which are not used in a restore." }
    fileprivate static let refusal = DBError.unsupported((refusals + ["The file cannot be restored."]).joined(separator: "\n"))

    private static func edited(isDestructive: Bool, warnings: [String], replacement: String? = nil) -> DumpInspection {
        var inspection = inspection(of: .sql)
        inspection.isDestructive = isDestructive
        inspection.warnings = warnings
        // An SQL file for PostgreSQL only replaces what it drops.
        inspection.canReplace = isDestructive
        inspection.replacement = replacement
        return inspection
    }
}
