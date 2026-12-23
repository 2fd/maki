import CryptoKit
import DBCore
import DBNet
import Foundation

extension PostgresConnection {
    /// From the startup message to the first ReadyForQuery.
    nonisolated(nonsending) func logIn(to target: ConnectionTarget, password: String?, database: String?) async throws {
        // Only parameters that PgBouncer accepts: it refuses every setting that it does not track. They are also the ones of psql, which
        // every service documents. `options` only goes when the user wrote it.
        var parameters = [(name: "user", value: target.user)]
        if let database, !database.isEmpty { parameters.append(("database", database)) }
        parameters.append(("client_encoding", "UTF8"))
        parameters.append(("application_name", target.parameters.applicationName ?? AppIdentity.appName))
        if let options = target.parameters.options { parameters.append(("options", options)) }
        try await send(FrontendMessage.startup(parameters))

        var login = Login(user: target.user, password: password, channelBinding: target.parameters.channelBinding, stream: stream, isLoopback: route.isLoopback)
        while true {
            switch try await receive() {
            case .authentication(let request):
                if let answer = try login.answer(request) { try await send(answer) }
            case .readyForQuery:
                guard login.isAccepted else { throw Login.outOfOrder }
                return
            case .error(let report):
                var error = report.error { _ in nil }
                // Class 28 is “invalid authorization specification”.
                if error.code?.hasPrefix("28") == true { throw DBError.authentication(error.message) }
                if target.parameters.options != nil, error.hint == nil, error.message.contains(/option|startup parameter/.ignoresCase()) {
                    error.hint = "The connection sends “options”, and most poolers refuse it. Connect to the server without the pooler, or remove that parameter."
                }
                throw DBError.server(error)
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
    let user: String
    let password: String?
    let channelBinding: ChannelBinding
    let stream: ByteStream
    let isLoopback: Bool
    private(set) var isAccepted = false
    private var hasSentCredential = false
    private var scram: SCRAMClient?

    static let outOfOrder = DBError.protocolViolation("The server sent an unexpected message during the login.")

    init(user: String, password: String?, channelBinding: ChannelBinding, stream: ByteStream, isLoopback: Bool) {
        self.user = user
        self.password = password
        self.channelBinding = channelBinding
        self.stream = stream
        self.isLoopback = isLoopback
    }

    mutating func answer(_ request: BackendMessage.Authentication) throws -> Data? {
        guard !isAccepted else { throw Self.outOfOrder }
        switch request {
        case .ok:
            guard scram?.isServerVerified != false else {
                throw DBError.authentication("The server accepted the login without proving its identity. It may be an impostor.")
            }
            // An impostor can also say that it needs no password.
            guard channelBinding != .require || scram?.isChannelBound == true else {
                throw DBError.authentication("Channel binding is required, and the server accepted the login without it. It may be an impostor.")
            }
            isAccepted = true
            return nil
        case .cleartextPassword:
            try refuseWithoutBinding()
            guard stream.isEncrypted || isLoopback else {
                throw DBError.authentication("The server asks for the password in clear text over a connection without TLS. The password was not sent.")
            }
            return try FrontendMessage.password(try credential())
        case .md5Password(let salt):
            try refuseWithoutBinding()
            let stored = Self.md5(Data((try credential() + user).utf8))
            return try FrontendMessage.password("md5" + Self.md5(Data(stored.utf8) + salt))
        case .sasl(let mechanisms):
            let unknown = DBError.authentication("The server asks for a login method that this app does not support: \(Self.list(mechanisms)).")
            guard mechanisms.contains(where: { $0.hasPrefix(SCRAMClient.Mechanism.sha256.rawValue) }) else { throw unknown }
            let binding = try channelBinding.choose(offered: mechanisms, over: stream)
            // The server takes the user from the startup message and ignores the one here.
            var client = SCRAMClient(.sha256, username: "", password: try credential(), binding: binding)
            guard mechanisms.contains(client.name) else { throw unknown }
            let first = client.clientFirstMessage()
            scram = client
            return try FrontendMessage.saslInitialResponse(mechanism: client.name, first)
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

    private func refuseWithoutBinding() throws {
        guard channelBinding == .require else { return }
        throw DBError.authentication("Channel binding is required, and the server asks for the password in another way. The password was not sent.")
    }

    private mutating func credential() throws -> String {
        guard !hasSentCredential else { throw Self.outOfOrder }
        guard let password, !password.isEmpty else {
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
