import CryptoKit
import DBCore
import DBNet
import Foundation

extension PostgresConnection {
    /// From the startup message to the first ReadyForQuery.
    nonisolated(nonsending) func logIn(to target: ConnectionTarget, database: String?) async throws {
        // Only parameters that PgBouncer accepts: it rejects `options` and every setting that it does not track.
        var parameters = [(name: "user", value: target.user)]
        if let database, !database.isEmpty { parameters.append(("database", database)) }
        parameters.append(("client_encoding", "UTF8"))
        parameters.append(("application_name", target.config.options["application_name"] ?? AppIdentity.appName))
        try await send(FrontendMessage.startup(parameters))

        var login = Login(target: target, isEncrypted: stream.isEncrypted)
        while true {
            switch try await receive() {
            case .authentication(let request):
                if let answer = try login.answer(request) { try await send(answer) }
            case .readyForQuery:
                guard login.isAccepted else { throw Login.outOfOrder }
                return
            case .error(let report):
                let error = report.error { _ in nil }
                // Class 28 is “invalid authorization specification”.
                throw error.code?.hasPrefix("28") == true ? DBError.authentication(error.message) : .server(error)
            case .backendKey, .parameterStatus, .notice, .progress:
                continue
            default:
                throw Login.outOfOrder
            }
        }
    }
}

/// Decides what to answer to each authentication request. A server gets one credential, in one way: it cannot ask for the
/// password in clear after it saw a hash.
private struct Login {
    let target: ConnectionTarget
    let isEncrypted: Bool
    private(set) var isAccepted = false
    private var hasSentCredential = false
    private var scram: SCRAMClient?

    static let outOfOrder = DBError.protocolViolation("The server sent an unexpected message during the login.")

    init(target: ConnectionTarget, isEncrypted: Bool) {
        self.target = target
        self.isEncrypted = isEncrypted
    }

    mutating func answer(_ request: BackendMessage.Authentication) throws -> Data? {
        guard !isAccepted else { throw Self.outOfOrder }
        switch request {
        case .ok:
            guard scram?.isServerVerified != false else {
                throw DBError.authentication("The server accepted the login without proving its identity. It may be an impostor.")
            }
            isAccepted = true
            return nil
        case .cleartextPassword:
            guard isEncrypted || target.isLoopback else {
                throw DBError.authentication("The server asks for the password in clear text over a connection without TLS. The password was not sent.")
            }
            return try FrontendMessage.password(try credential())
        case .md5Password(let salt):
            let stored = Self.md5(Data((try credential() + target.user).utf8))
            return try FrontendMessage.password("md5" + Self.md5(Data(stored.utf8) + salt))
        case .sasl(let mechanisms):
            guard mechanisms.contains(SCRAMClient.Mechanism.sha256.rawValue) else {
                throw DBError.authentication("The server asks for a login method that this app does not support: \(Self.list(mechanisms)).")
            }
            // The server takes the user from the startup message and ignores the one here.
            var client = SCRAMClient(.sha256, username: "", password: try credential())
            let first = client.clientFirstMessage()
            scram = client
            return try FrontendMessage.saslInitialResponse(mechanism: SCRAMClient.Mechanism.sha256.rawValue, first)
        case .saslContinue(let challenge):
            guard let answer = try scram?.clientFinalMessage(serverFirst: challenge) else { throw Self.outOfOrder }
            return try FrontendMessage.saslResponse(answer)
        case .saslFinal(let outcome):
            guard scram != nil else { throw Self.outOfOrder }
            try scram?.verify(serverFinal: outcome)
            return nil
        case .unsupported(let method):
            throw DBError.authentication("The server asks for a login method that this app does not support: \(method).")
        }
    }

    private mutating func credential() throws -> String {
        guard !hasSentCredential else { throw Self.outOfOrder }
        guard let password = target.config.password, !password.isEmpty else {
            throw DBError.authentication("The server asks for a password, and the connection has none.")
        }
        hasSentCredential = true
        return password
    }

    private static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
    }

    private static func list(_ mechanisms: [String]) -> String {
        let names = mechanisms.prefix(4).map { String($0.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(40)) }
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }
}
