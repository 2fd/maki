import DBCore
import DBNet
import Foundation

/// What is known about a server and its token before the session starts.
struct LibSQLAccess: Sendable {
    let dialect: LibSQLSession.Dialect
    let info: ServerInfo
    let guarantee: ReadOnlyGuarantee
    /// It is `sqld`, and not another program that speaks like it.
    let isStandard: Bool

    static func connect(_ server: HranaServer, purpose: SessionPurpose, timeout: Duration) async throws -> LibSQLAccess {
        do {
            return try await withTimeout(timeout, "“\(server.address.hostName)” did not answer in time.") { try await find(server, purpose) }
        } catch let failure as HranaFailure { throw failure.error } catch { throw error.asDBError }
    }

    private static func find(_ server: HranaServer, _ purpose: SessionPurpose) async throws -> LibSQLAccess {
        let request = Duration.seconds(60)
        let test = HranaRequest.execute("SELECT sqlite_version()"), dialect: LibSQLSession.Dialect, answer: HranaResponse
        do {
            answer = try await server.pipeline([test, .close], baton: nil, at: server.address, timeout: request).responses[0]
            dialect = .streams
        } catch let failure as HranaFailure where failure.kind == .missing {
            // A server without this page, or an address without a database. The other page tells which.
            do { answer = try await server.pipeline([test], baton: nil, at: server.address, path: "v2/pipeline", timeout: request).responses[0] } catch let other as HranaFailure {
                throw other.kind == .missing ? failure : other
            }
            dialect = .singleRequests
        }
        if let error = answer.error { throw server.error(error) }
        guard let library = answer.result.rows.first?.first?.displayText else { throw HranaServer.unreadable }

        if dialect == .singleRequests, case .agent(readOnly: true) = purpose {
            throw DBError.unsupported("This server cannot say whether a statement only reads, so agents cannot use it with Read-only access. A server of libSQL with Hrana 3 can.")
        }
        let program = server.address.isCloud ? nil : try? await server.version(timeout: .seconds(5))
        let isStandard = program?.hasPrefix("sqld ") == true
        let version = isStandard ? program?.split(separator: " ").dropFirst().first.map(String.init) : nil
        let info = ServerInfo(product: server.address.isCloud ? "Turso" : "libSQL", version: (version ?? library).printable(limit: 40))
        return LibSQLAccess(dialect: dialect, info: info, guarantee: purpose.isReadOnly ? try await guarantee(server, dialect, isStandard: isStandard) : .unchecked,
                            isStandard: isStandard)
    }

    // MARK: Who stops the changes

    /// `sqld` takes this PRAGMA for a change, although it only answers, so it refuses it for a token that can only read. Nobody documents that
    /// for Turso Cloud, which is another program, and there this proves nothing.
    private static let harmlessChange = "PRAGMA user_version"

    private static func guarantee(_ server: HranaServer, _ dialect: LibSQLSession.Dialect, isStandard: Bool) async throws -> ReadOnlyGuarantee {
        guard dialect == .streams else {
            return .app(reason: "This app blocks changes. The server cannot check what a statement does, and every login of it can write.")
        }
        guard isStandard else {
            return .app(reason: server.tokenSaysReadOnly == true ? "This app blocks changes. The token says that it only reads, but nobody could check it."
                : "This app blocks changes. Give agents a token that only reads: “turso db tokens create <database> --read-only”.")
        }
        switch try await ask(server) {
        case .readOnly: return .server(reason: "The server refuses changes: the token can read, and it was refused for what needs more than that.")
        case .readWrite, .administrator: return .app(reason: "This app blocks changes, but the token could make them. With a token that only reads, the server refuses them too.")
        case nil: return .app(reason: "This app blocks changes. It could not check whether the token can make them.")
        }
    }

    /// Only for `sqld`.
    private static func ask(_ server: HranaServer) async throws -> UserAccess? {
        do {
            let answer = try await server.pipeline([.execute(harmlessChange), .close], baton: nil, at: server.address, timeout: .seconds(60)).responses[0]
            return answer.error == nil ? .readWrite : nil
        } catch let failure as HranaFailure {
            if case .server(let error) = failure.error, failure.kind == .refused, error.isForbidden { return .readOnly }
            if failure.error == .cancelled { throw failure }
            return nil
        }
    }

    /// For what the app shows. Turso signs the token, so what it says of itself is enough for that, but it is not a guarantee (D14).
    static func access(_ server: HranaServer, _ dialect: LibSQLSession.Dialect, isStandard: Bool) async throws -> UserAccess? {
        guard dialect == .streams else { return nil }
        guard isStandard else { return server.tokenSaysReadOnly.map { $0 ? .readOnly : .readWrite } }
        do { return try await ask(server) } catch let failure as HranaFailure { throw failure.error }
    }
}

extension ServerError {
    /// The status 403.
    var isForbidden: Bool { message.hasPrefix(HranaServer.forbidden) }
}

extension HranaServer {
    static let forbidden = "The token does not allow this."

    /// What the token says about itself, which nobody checked. `nil` if it does not say it in a way that this app knows.
    var tokenSaysReadOnly: Bool? {
        let parts = token?.split(separator: ".", omittingEmptySubsequences: false) ?? []
        guard parts.count == 3 else { return nil }
        let base64 = parts[1].replacing("-", with: "+").replacing("_", with: "/")
        guard let data = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)) else { return nil }
        var reader = JSONReader(data), access: String?
        guard (try? reader.object({ reader, key in if key == "a" { access = try reader.optionalString() } else { try reader.skip() } })) != nil else { return nil }
        return access.map { $0 == "ro" }
    }
}
