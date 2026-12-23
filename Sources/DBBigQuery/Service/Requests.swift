import DBCore
import Foundation

// What is sent to run a query. Google wants the numbers of 64 bits as strings.

/// `jobs.insert`. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/Job
struct JobRequest: Encodable {
    struct Reference: Encodable { let projectId: String; let jobId: String?; let location: String? }
    struct Configuration: Encodable {
        struct Query: Encodable {
            let query: String
            let useLegacySql = false
            var defaultDataset: DatasetReference?
            var maximumBytesBilled: String?
        }
        var query: Query
        var dryRun: Bool?
        var jobTimeoutMs: String?
        var labels: [String: String]?
    }

    let jobReference: Reference
    let configuration: Configuration

    init(project: String, id: String? = nil, location: String?, configuration: Configuration) {
        jobReference = Reference(projectId: project, jobId: id, location: location)
        self.configuration = configuration
    }
}

/// `jobs.query`, which also takes the token that only reads. https://docs.cloud.google.com/bigquery/docs/reference/rest/v2/jobs/query
struct QueryRequest: Encodable {
    struct Format: Encodable { let useInt64Timestamp = true }

    let query: String
    let useLegacySql = false
    var defaultDataset: DatasetReference?
    var location: String?
    var dryRun: Bool?
    var maxResults: Int?
    /// How long the answer can wait for the query. After it, the query goes on.
    var timeoutMs: Int?
    var jobTimeoutMs: String?
    var maximumBytesBilled: String?
    var labels: [String: String]?
    let formatOptions = Format()
}

struct DatasetReference: Encodable, Sendable { let projectId: String; let datasetId: String }

struct EmptyRequest: Encodable {}

/// A table, a view or a routine.
struct ObjectPath: Sendable, Hashable, CustomStringConvertible {
    var project: String
    var dataset: String
    var name: String

    init(project: String, dataset: String, name: String) { (self.project, self.dataset, self.name) = (project, dataset, name) }

    /// - Parameter key: of the name: `tableId` or `routineId`.
    init?(_ reply: Reply, name key: String) {
        guard let project = reply.text("projectId"), let dataset = reply.text("datasetId"), let name = reply.text(key) else { return nil }
        self.init(project: project, dataset: dataset, name: name)
    }

    var description: String { "\(project).\(dataset).\(name)" }
    var tableAddress: [String] { ["projects", project, "datasets", dataset, "tables", name] }
    var routineAddress: [String] { ["projects", project, "datasets", dataset, "routines", name] }

    /// The views that every project has about itself. Their dataset can also be a region.
    var isSystem: Bool {
        [dataset, name].contains { $0.uppercased() == "INFORMATION_SCHEMA" || $0.uppercased().hasPrefix("INFORMATION_SCHEMA.") }
    }
}

struct JobReference: Sendable, Hashable {
    var project: String
    var id: String
    var location: String?

    init(project: String, id: String, location: String?) { (self.project, self.id, self.location) = (project, id, location) }

    /// `nil` for a trial, which leaves no job behind.
    init?(_ reply: Reply?) {
        guard let reply, let project = reply.text("projectId"), let id = reply.text("jobId") else { return nil }
        self.init(project: project, id: id, location: reply.text("location"))
    }
}
