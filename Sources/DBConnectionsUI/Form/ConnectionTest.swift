import DBCore
import Foundation

/// What a server answered to a test (CON-6).
struct ServerReport: Sendable, Hashable {
    var product: String
    var version: String
    /// One round trip, without the time to connect.
    var latency: Duration

    var latencyText: String {
        if latency < .milliseconds(1) { return "less than 1 ms" }
        return latency < .seconds(1)
            ? "\(Int(latency / .milliseconds(1))) ms"
            : "\((latency / .seconds(1)).formatted(.number.precision(.fractionLength(1)))) s"
    }
}

/// Why something failed, ready to show. Part of it may come from a server.
struct FailureText: Sendable, Hashable {
    var message: String
    /// Detail and hint of a server error.
    var detail: String?

    init(_ error: any Error) {
        message = displayable(error.localizedDescription, limit: 1000)
        if case .server(let error) = error as? DBError {
            detail = nonEmpty([error.detail, error.hint.map { "Hint: \($0)" }].compactMap(\.self).map { displayable($0, limit: 1000) }.joined(separator: "\n"))
        }
        if message.isEmpty { message = "The server gave no reason." }
    }
}

enum ConnectionTest {
    /// Opens a session as the window of the connection would, asks the server for one answer and closes it.
    static func run(_ config: ConnectionConfig, with sessions: any SessionProviding) async throws -> ServerReport {
        let session = try await sessions.openSession(for: config, purpose: .interactive(readOnly: config.safeMode == .readOnly))
        // Not awaited: a server that is slow to say goodbye must not delay the answer.
        defer { Task { await session.close() } }
        let latency = try await ContinuousClock().measure { try await session.ping() }
        let server = await session.serverInfo
        return ServerReport(product: displayable(server.product, limit: 60), version: displayable(server.version, limit: 60), latency: latency)
    }
}

/// Text from a server, cut and without characters that could disguise it.
func displayable(_ text: String, limit: Int) -> String {
    let scalars = text.unicodeScalars.lazy.map { scalar -> Unicode.Scalar in
        switch scalar.properties.generalCategory {
        case .control where scalar == "\n": scalar
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: " "
        default: scalar
        }
    }
    var result = String.UnicodeScalarView()
    for scalar in scalars.prefix(limit) { result.append(scalar) }
    let clean = trimmed(String(result))
    return result.count == limit ? clean + "…" : clean
}
