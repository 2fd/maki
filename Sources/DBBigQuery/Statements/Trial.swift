import DBCore
import Foundation

/// What BigQuery says about a statement without running it (`dryRun`). It is free. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/Job#JobStatistics2
struct Trial: Sendable {
    /// `SELECT`, `INSERT`, `SCRIPT`, … `nil` when the answer does not have it.
    let statementType: String?
    /// The region where it would run.
    let location: String?
    private let bytes: Int64?
    private let accuracy: String?
    let tables: Set<ObjectPath>
    let routines: Set<ObjectPath>

    /// The answer of `jobs.query`, or a job of `jobs.insert`. Only the second one has the tables, the routines and the accuracy.
    init(_ reply: Reply) {
        let statistics = reply.object("statistics"), query = statistics?.object("query")
        statementType = (query?.text("statementType") ?? reply.text("statementType"))?.uppercased()
        location = reply.object("jobReference")?.text("location") ?? reply.text("location")
        bytes = query?.amount("totalBytesProcessed") ?? statistics?.amount("totalBytesProcessed") ?? reply.amount("totalBytesProcessed")
        accuracy = query?.text("totalBytesProcessedAccuracy")
        // The views have a list of their own: the other one has the tables that they read.
        tables = Set(["referencedTables", "referencedLogicalViews"].flatMap { query?.objects($0) ?? [] }.compactMap { ObjectPath($0, name: "tableId") })
        routines = Set((query?.objects("referencedRoutines") ?? []).compactMap { ObjectPath($0, name: "routineId") })
    }

    /// Only one type is a query and nothing else. A type that this app does not know is not a read.
    var kind: StatementKind { Self.kind(statementType) }
    var isChangeOfRows: Bool { Self.changesOfRows.contains(statementType ?? "") }

    /// It costs what it reads, as a query does. The others can also pay for something else, such as the training of a model.
    var isPriced: Bool { kind == .read || isChangeOfRows || statementType == "CREATE_TABLE_AS_SELECT" }
    /// It reads no data, so there is nothing to charge for.
    var changesOnlyTheSchema: Bool {
        kind == .schemaChange && bytes ?? 0 == 0 && !["CREATE_TABLE_AS_SELECT", "CREATE_MODEL", "CREATE_MATERIALIZED_VIEW"].contains(statementType)
    }

    private static let changesOfRows: Set = ["INSERT", "UPDATE", "DELETE", "MERGE", "TRUNCATE_TABLE"]

    static func kind(_ type: String?) -> StatementKind {
        guard let type else { return .unknown }
        if type == "SELECT" { return .read }
        if changesOfRows.contains(type) || type == "LOAD_DATA" { return .write }
        if ["CREATE_", "DROP_", "ALTER_", "UNDROP_"].contains(where: type.hasPrefix) { return .schemaChange }
        if ["GRANT_", "REVOKE_", "EXPORT_"].contains(where: type.hasPrefix) { return .administration }
        return .unknown
    }

    /// Zero can mean that BigQuery cannot tell, as with the tables of other services.
    var scan: QueryEstimate.Scan {
        guard let bytes, bytes > 0 else { return .unknown }
        // `LOWER_BOUND`, and also `UNKNOWN` or no word about it: it is the least that somebody has to know.
        return isTheMost ? .atMost(bytes) : .atLeast(bytes)
    }

    private var isTheMost: Bool { accuracy == "PRECISE" || accuracy == "UPPER_BOUND" }
    /// It has tables to read, and BigQuery does not say that it reads nothing of them.
    var hidesItsScan: Bool { !tables.isEmpty && scan == .unknown && !isTheMost }
}

/// https://cloud.google.com/bigquery/pricing
enum OnDemandPrice {
    /// Of the region of the United States. The others have their own.
    private static let dollarsPerTebibyte: Decimal = 6.25
    private static let smallest: Int64 = 10 << 20

    static func covers(_ region: String?) -> Bool { region?.uppercased() == "US" }

    /// - Parameter tables: Each one costs as much as 10 MiB at least.
    static func cost(of bytes: Int64, tables: Int) -> QueryEstimate.Cost {
        let least = smallest * Int64(min(max(1, tables), 10_000))
        return QueryEstimate.Cost(amount: Decimal(max(bytes, least)) * dollarsPerTebibyte / Decimal(Int64(1) << 40))
    }

    static func text(_ cost: QueryEstimate.Cost) -> String {
        cost.amount < 0.01 ? "less than $0.01" : "about $" + cost.amount.formatted(.number.precision(.fractionLength(2)).grouping(.automatic).locale(Locale(identifier: "en_US")))
    }
}
