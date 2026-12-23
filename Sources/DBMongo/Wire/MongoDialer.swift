import CryptoKit
import DBCore
import DBLanguage
import DBNet
import Foundation

/// An authenticated connection and what its server said.
struct MongoConnection: Sendable {
    let socket: MongoSocket
    let server: ServerDescription
}

/// Opens connections to one address.
struct MongoDialer: Sendable {
    let config: ConnectionConfig
    let options: MongoOptions
    let endpoint: HostPort
    /// Differs from the host of `endpoint` when going through a tunnel (ENG-2).
    let tlsServerName: String
    let connectTimeout: Duration

    init(config: ConnectionConfig, endpoint: HostPort, tlsServerName: String, connectTimeout: Duration) throws(DBError) {
        self.config = config
        options = try MongoOptions(config)
        self.endpoint = endpoint
        self.tlsServerName = tlsServerName
        self.connectTimeout = connectTimeout
    }

    func open() async throws -> MongoConnection {
        try await connect { socket in
            var hello = self.hello
            let username = config.username.flatMap { $0.isEmpty ? nil : $0 }
            if let username, options.mechanism == nil {
                hello["saslSupportedMechs"] = .string("\(options.authenticationSource).\(username)")
            }
            let server = try ServerDescription(hello: try await socket.run(hello))
            if let username {
                guard let password = config.password, !password.isEmpty else {
                    throw DBError.authentication("The connection has a user but no password.")
                }
                let login = MongoLogin(username: username, source: options.authenticationSource,
                                       mechanism: options.mechanism ?? MongoLogin.mechanism(offered: server.mechanisms))
                try await login.run(on: socket, password: password)
            }
            return MongoConnection(socket: socket, server: server)
        }
    }

    /// Asks a server who it is, without logging in.
    func describeServer() async throws -> ServerDescription {
        try await connect { socket in
            defer { socket.close() }
            return try ServerDescription(hello: try await socket.run(hello))
        }
    }

    private func connect<Result: Sendable>(_ handshake: @escaping @Sendable (MongoSocket) async throws -> Result) async throws -> Result {
        try await withTimeout(connectTimeout, "\(endpoint) accepted the connection but did not answer in time.") {
            let socket = MongoSocket(try await ByteStream.connect(to: endpoint, tls: config.tls, tlsServerName: tlsServerName,
                                                                 timeout: connectTimeout, bufferLimit: WireMessage.maximumSize))
            do {
                return try await handshake(socket)
            } catch {
                socket.close()
                throw (error as? ServerFailure)?.dbError ?? error
            }
        }
    }

    /// The old name of `hello` works in every server, and the specification asks for it in the first message:
    /// https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md
    private var hello: MongoDocument {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return [
            "isMaster": 1,
            "helloOk": true,
            "client": [
                // Servers reject names over 128 bytes; a character cut in half becomes a replacement one of 3 bytes.
                "application": ["name": .string(String(decoding: options.applicationName.utf8.prefix(125), as: UTF8.self))],
                "driver": ["name": .string(AppIdentity.appName), "version": .string(AppIdentity.version)],
                "os": ["type": "Darwin", "name": "macOS", "architecture": .string(architecture),
                       "version": .string("\(system.majorVersion).\(system.minorVersion)")],
            ],
        ]
    }
}

/// SCRAM through `saslStart` and `saslContinue`: https://github.com/mongodb/specifications/blob/master/source/auth/auth.md
struct MongoLogin: Sendable {
    /// Servers finish in two or three steps.
    private static let maximumSteps = 5

    let username: String
    let source: String
    let mechanism: SCRAMClient.Mechanism
    /// Only tests pass one.
    var nonce = SCRAMClient.randomNonce()

    static func mechanism(offered: [String]?) -> SCRAMClient.Mechanism {
        offered?.contains(SCRAMClient.Mechanism.sha256.rawValue) == true ? .sha256 : .sha1
    }

    func run(on socket: MongoSocket, password: String) async throws {
        guard !username.utf8.contains(0), !password.utf8.contains(0) else {
            throw DBError.authentication("The user and the password cannot contain null characters.")
        }
        var client = SCRAMClient(mechanism, username: username, password: mechanism == .sha1 ? digest(password) : password, nonce: nonce)
        var command: MongoDocument = [
            "saslStart": 1, "mechanism": .string(mechanism.rawValue), "payload": .binary(client.clientFirstMessage(), subtype: 0),
            "options": ["skipEmptyExchange": true],
        ]
        for step in 1...Self.maximumSteps {
            let reply: MongoDocument
            do {
                reply = try await socket.run(command, database: source)
            } catch let failure as ServerFailure {
                throw explain(failure)
            }
            guard case .binary(let payload, _) = reply["payload"], let conversation = reply["conversationId"] else {
                throw DBError.protocolViolation("The server sent a malformed login message.")
            }
            var answer = Data()
            switch step {
            case 1: answer = try client.clientFinalMessage(serverFirst: payload)
            case 2: try client.verify(serverFinal: payload)
            // Old servers want one more empty message.
            default: break
            }
            if reply["done"] == .bool(true) {
                guard client.isServerVerified else { throw DBError.authentication("The server ended the login before proving its identity.") }
                return
            }
            command = ["saslContinue": 1, "conversationId": conversation, "payload": .binary(answer, subtype: 0)]
        }
        throw DBError.protocolViolation("The server did not finish the login.")
    }

    /// SCRAM-SHA-1 takes the password hash of the first versions of MongoDB.
    private func digest(_ password: String) -> String {
        Insecure.MD5.hash(data: Data("\(username):mongo:\(password)".utf8)).map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }

    /// Never quotes the server: its message could repeat what was sent (CON-9).
    private func explain(_ failure: ServerFailure) -> DBError {
        switch failure.error.code {
        // Atlas answers a wrong user or password with its own code.
        case "AuthenticationFailed", "UserNotFound", "AtlasError", "18", "11", "8000":
            .authentication("The server rejected the user or the password. The user was looked up in the database “\(source)” (authSource).")
        case "MechanismUnavailable", "334":
            .authentication("The user cannot log in with \(mechanism.rawValue).")
        case let code:
            .authentication("The login failed\(code.map { " (\($0))" } ?? "").")
        }
    }
}
