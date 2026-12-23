import DBCore
import DBNet
import Foundation

/// Why the service, or one of its jobs, did not do what it was asked. https://docs.cloud.google.com/bigquery/docs/error-messages
struct ServiceFailure: Error {
    /// `invalidQuery`, `accessDenied`, … It is the `code` of the `ServerError` that the user sees.
    let reason: String
    let message: String
    /// The token does not allow the call, whatever the account can do.
    let isAboutScopes: Bool
    /// The service itself said it, and not something on the way to it.
    private let isReadable: Bool
    private let status: Int?

    init(_ response: HTTPResponse) {
        status = response.status
        let error = (try? Reply(response.body))?.object("error"), first = error?.objects("errors").first
        isReadable = error != nil
        reason = first?.text("reason") ?? (response.status >= 500 ? Reason.backend : response.status == 429 ? Reason.rateLimit : error?.text("status") ?? "")
        message = Self.excerpt(error?.text("message") ?? first?.text("message") ?? "")
        isAboutScopes = response.status == 403 && (reason == "insufficientPermissions"
            || error?.objects("details").contains { $0.text("reason") == "ACCESS_TOKEN_SCOPE_INSUFFICIENT" } == true
            || response.headers["www-authenticate"]?.contains("insufficient_scope") == true)
    }

    /// The `errorResult` of a job.
    init(job error: Reply) {
        (reason, message) = (error.text("reason") ?? "", Self.excerpt(error.text("message") ?? "BigQuery did not say why the job failed."))
        (isAboutScopes, isReadable, status) = (false, true, nil)
    }

    /// Reasons that change what the app does next.
    enum Reason {
        static let backend = "backendError"
        static let rateLimit = "rateLimitExceeded"
        static let notFound = "notFound"
        static let duplicate = "duplicate"
        static let stopped = "stopped"
        static let bytesLimit = "bytesBilledLimitExceeded"
        static let tooLarge = "responseTooLarge"
        /// It would say the same to the statement when it runs.
        static let refusals: Set = ["invalidQuery", "invalid", notFound, "accessDenied"]
        /// Asking again can work. For a statement they say nothing about whether it ran.
        static let passing: Set = [backend, rateLimit, "internalError", "jobInternalError", "jobRateLimitExceeded", "jobBackendError", "tableUnavailable"]
    }

    var error: DBError {
        guard isReadable || (status ?? 0) >= 500 else {
            return .protocolViolation("Something answered with the status \(status ?? 0) instead of BigQuery. Check the proxy or the firewall of your network.")
        }
        if status == 401 { return .authentication("BigQuery did not accept the login. \(message)".trimmingCharacters(in: .whitespaces)) }
        return .server(ServerError(message: message.isEmpty ? "BigQuery cannot answer now." : message, code: reason.isEmpty ? nil : reason))
    }

    private static func excerpt(_ text: String) -> String { text.count > 4000 ? text.prefix(4000) + "…" : text }
}

extension DBError {
    /// The reason that BigQuery gave.
    var reason: String? { if case .server(let error) = self { error.code } else { nil } }

    var isAboutTheStatement: Bool { reason.map(ServiceFailure.Reason.refusals.contains) ?? false }

    /// It says nothing about the statement, and the next try can work.
    var isPassing: Bool {
        switch self {
        case .connection, .timeout, .outcomeUnknown, .protocolViolation: true
        case .server(let error): ServiceFailure.Reason.passing.contains(error.code ?? "")
        default: false
        }
    }

    /// Of a request for a job: BigQuery may have made the job.
    var leavesDoubts: Bool {
        switch self {
        case .outcomeUnknown, .protocolViolation: true
        case .server(let error): ["backendError", "internalError", ServiceFailure.Reason.duplicate].contains(error.code ?? "")
        // A connection that failed, or a limit of time, before the request left.
        default: false
        }
    }

    /// With the place of the mistake in `statement`, and with what to do about it.
    func explained(for statement: String, _ place: BigQueryProject, location: String?, byteLimit: Int64) -> DBError {
        guard case .server(var error) = self else { return self }
        error.position = StatementPosition.offset(in: statement, message: error.message)
        switch error.code {
        case ServiceFailure.Reason.bytesLimit:
            error.hint = "This connection lets a query read \(ByteText.size(byteLimit)) at most. Read fewer columns or partitions, or change the limit in the settings of the connection."
        case ServiceFailure.Reason.notFound:
            var hints: [String] = []
            if let location { hints.append("A query only finds data of its region, and this one is for \(location).") }
            if place.payingProject != place.project { hints.append("A name without a project is looked up in “\(place.payingProject)”, which pays: write the project too, as in `\(place.project).dataset.table`.") }
            error.hint = hints.isEmpty ? nil : hints.joined(separator: " ")
        case ServiceFailure.Reason.tooLarge: error.hint = "Add a LIMIT, or ask for fewer columns."
        default: break
        }
        return .server(error)
    }
}

/// `Syntax error: Unexpected identifier "SELEC" at [1:8]`
enum StatementPosition {
    /// Columns count characters, and a tab goes to the next multiple of 8.
    static func offset(in statement: String, message: String) -> Int? {
        guard let match = message.matches(of: /\[(\d{1,9}):(\d{1,9})\]/).last, let line = Int(match.1), let column = Int(match.2), line > 0, column > 0 else { return nil }
        let scalars = statement.unicodeScalars
        var index = scalars.startIndex, current = 1
        while current < line {
            guard let end = scalars[index...].firstIndex(where: { $0 == "\n" || $0 == "\r" }) else { return nil }
            index = scalars.index(after: end)
            if scalars[end] == "\r", index < scalars.endIndex, scalars[index] == "\n" { index = scalars.index(after: index) }
            current += 1
        }
        var position = 1
        while position < column, index < scalars.endIndex, scalars[index] != "\n" {
            position = scalars[index] == "\t" ? ((position - 1) / 8 + 1) * 8 + 1 : position + 1
            index = scalars.index(after: index)
        }
        return statement.utf16.distance(from: statement.startIndex, to: index)
    }
}
