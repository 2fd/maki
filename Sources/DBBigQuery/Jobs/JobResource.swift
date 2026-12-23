import DBCore

/// https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/Job
struct JobResource: Sendable {
    let reference: JobReference?
    let isDone: Bool
    /// Why it failed.
    let failure: DBError?
    let statementType: String?
    let affectedRows: Int64?
    let usage: DataUsage?
    /// Of a script: a statement, and not an expression of it.
    let isStatement: Bool

    init(_ reply: Reply) {
        reference = JobReference(reply.object("jobReference"))
        let status = reply.object("status"), statistics = reply.object("statistics"), query = statistics?.object("query")
        isDone = status?.text("state") == "DONE"
        failure = status?.object("errorResult").map { ServiceFailure(job: $0).error }
        statementType = query?.text("statementType")?.uppercased()
        affectedRows = query?.amount("numDmlAffectedRows")
        usage = query.flatMap(DataUsage.init)
        isStatement = statistics?.object("scriptStatistics")?.text("evaluationKind") == "STATEMENT"
    }
}
