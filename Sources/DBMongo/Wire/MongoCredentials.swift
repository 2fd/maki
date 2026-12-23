import DBCore
import DBLanguage
import DBNet

/// How a session logs in, decided before it connects.
enum MongoCredentials: Sendable {
    case none
    /// Without a mechanism, the server says which ones the user has.
    case password(username: String, password: String, source: String, SCRAMClient.Mechanism?)
    /// The certificate of the TLS connection is the login (ATL-2). `subject` is only the name that the connection string expects in it.
    case certificate(subject: String?)

    /// Has the users that are not of the server, such as the ones of certificates.
    private static let externalSource = "$external"

    init(_ config: ConnectionConfig, _ options: MongoOptions, _ purpose: SessionPurpose) throws(DBError) {
        let username = config.username.flatMap { $0.isEmpty ? nil : $0 }, password = config.password.flatMap { $0.isEmpty ? nil : $0 }
        switch options.mechanism {
        case .certificate:
            // Agents have a user of their own (D13): the certificate still opens the TLS connection, but it is the one of somebody else.
            if case .agent = purpose, let username, let password {
                self = .password(username: username, password: password, source: Self.source(options), nil)
                return
            }
            guard password == nil else {
                throw .authentication("The connection has a password, and also asks to log in with a client certificate (MONGODB-X509). Remove one of them.")
            }
            guard config.tls.clientIdentity != nil else {
                throw .authentication("The connection logs in with a client certificate (MONGODB-X509), and it has none. Choose its PEM file.")
            }
            guard config.tls.mode != .disable, config.tls.mode != .prefer else {
                throw .tls("The login with a client certificate needs TLS. Set the TLS mode to verify-full.")
            }
            self = .certificate(subject: username)
        case .scram, nil:
            guard let username else { self = .none; return }
            guard let password else { throw .authentication("The connection has a user but no password.") }
            let mechanism: SCRAMClient.Mechanism? = if case .scram(let mechanism) = options.mechanism { mechanism } else { nil }
            self = .password(username: username, password: password, source: Self.source(options), mechanism)
        }
    }

    /// No user with a password is in the external one.
    private static func source(_ options: MongoOptions) -> String { options.authenticationSource == externalSource ? "admin" : options.authenticationSource }

    /// Asks in the handshake which mechanisms the user has.
    func complete(_ hello: inout MongoDocument) {
        if case .password(let username, _, let source, nil) = self { hello["saslSupportedMechs"] = .string("\(source).\(username)") }
    }

    func logIn(to server: ServerDescription, on socket: MongoSocket) async throws {
        switch self {
        case .none: break
        case .password(let username, let password, let source, let mechanism):
            let login = MongoLogin(username: username, source: source, mechanism: mechanism ?? MongoLogin.mechanism(offered: server.mechanisms))
            try await login.run(on: socket, password: password)
        case .certificate(let subject): try await Self.presentCertificate(of: subject, on: socket)
        }
    }

    /// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#mongodb-x509
    private static func presentCertificate(of subject: String?, on socket: MongoSocket) async throws {
        var command: MongoDocument = ["authenticate": 1, "mechanism": "MONGODB-X509"]
        command["user"] = subject.map(MongoValue.string)
        do {
            _ = try await socket.run(command, database: externalSource)
        } catch let failure as ServerFailure {
            // Never quotes the server: its message could have who the user is.
            throw switch failure.code {
            case _ where failure.isOverload: MongoLogin.tooMuchWork
            case 18, 11, ServerFailure.Code.atlas:
                DBError.authentication("The server rejected the client certificate. It has to be in date, and the server needs a user for it"
                    + (subject == nil ? "." : ", with the same name that the connection has."))
            case 334, 2, 59: DBError.authentication("The server does not accept logins with a client certificate (MONGODB-X509).")
            default: DBError.authentication("The login with the client certificate failed\(failure.error.code.map { " (\($0))" } ?? "").")
            }
        }
    }
}

extension MongoCredentials: Redacted {
    var description: String {
        switch self {
        case .none: "no login"
        case .password: "login with a password"
        case .certificate: "login with a certificate"
        }
    }
}
