import DBCore
import DBLanguage
import DBNet
import Foundation

/// An authenticated connection and what its server said.
struct MongoConnection: Sendable {
    let socket: MongoSocket
    let server: ServerDescription
    /// How the server calls this client in `$currentOp`.
    let applicationName: String
    /// No other connection has that name.
    let hasOwnName: Bool
    /// Only checked for a read-only session.
    var guarantee = ReadOnlyGuarantee.unchecked
}

/// Opens connections to one address.
struct MongoDialer: Sendable {
    enum Use {
        /// The connection of a session.
        case session
        /// To stop the work of another connection.
        case help
    }

    let config: ConnectionConfig
    let options: MongoOptions
    let purpose: SessionPurpose
    let endpoint: HostPort
    /// Differs from the host of `endpoint` when going through a tunnel (ENG-2).
    let tlsServerName: String
    let connectTimeout: Duration
    let lookUpAgain: MongoTopology.ServerLookup?
    private let credentials: MongoCredentials

    init(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String, connectTimeout: Duration,
         lookUpAgain: MongoTopology.ServerLookup? = nil) throws(DBError) {
        self.config = config
        options = try MongoOptions(config)
        credentials = try MongoCredentials(config, options, purpose)
        self.purpose = purpose
        self.endpoint = endpoint
        self.tlsServerName = tlsServerName
        self.connectTimeout = connectTimeout
        self.lookUpAgain = lookUpAgain
    }

    func open(for use: Use = .session) async throws -> MongoConnection {
        let isFederated = MongoProduct.isFederated(host: config.primaryHost?.host ?? tlsServerName), applicationName = applicationName(isUnique: isFederated)
        return try await connect { socket in
            var hello = hello(as: applicationName)
            credentials.complete(&hello)
            let server = try ServerDescription(hello: try await socket.run(hello), isLoadBalanced: options.isLoadBalanced)
            try await credentials.logIn(to: server, on: socket)
            var connection = MongoConnection(socket: socket, server: server, applicationName: applicationName, hasOwnName: isFederated)
            // Again in every connection: somebody can change the user meanwhile, or it can be another server.
            if case .session = use, purpose.isReadOnly { connection.guarantee = try await askWhoStopsChanges(on: socket) }
            return connection
        }
    }

    /// Asks a server who it is, without logging in.
    func describeServer() async throws -> ServerDescription {
        try await connect { socket in
            defer { socket.close() }
            return try ServerDescription(hello: try await socket.run(hello(as: applicationName(isUnique: false))))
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

    /// Data Federation has no number for each connection, so there the name says which one it is.
    private func applicationName(isUnique: Bool) -> String {
        // Servers reject names over 128 bytes; a character cut in half becomes a replacement one of 3 bytes.
        func cut(_ size: Int) -> String { String(decoding: options.applicationName.utf8.prefix(size), as: UTF8.self) }
        return isUnique ? "\(cut(100)) \(String(UInt64.random(in: .min ... .max), radix: 36))" : cut(125)
    }

    /// The old name of `hello` works in every server, and the specification asks for it in the first message, except through a load balancer:
    /// https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md
    private func hello(as applicationName: String) -> MongoDocument {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let client: MongoDocument = [
            "application": ["name": .string(applicationName)],
            "driver": ["name": .string(AppIdentity.appName), "version": .string(AppIdentity.version)],
            "os": ["type": "Darwin", "name": "macOS", "architecture": .string(architecture),
                   "version": .string("\(system.majorVersion).\(system.minorVersion)")],
        ]
        return options.isLoadBalanced ? ["hello": 1, "helloOk": true, "loadBalanced": true, "client": .document(client)]
            : ["isMaster": 1, "helloOk": true, "client": .document(client)]
    }

    /// D14. A server that does not answer the question is not an error: then the app is the only one that stops the changes.
    private func askWhoStopsChanges(on socket: MongoSocket) async throws -> ReadOnlyGuarantee {
        if case .none = credentials { return UserPrivileges.unauthenticated.guarantee }
        do {
            return UserPrivileges(connectionStatus: try await socket.run(["connectionStatus": 1, "showPrivileges": true])).guarantee
        } catch is ServerFailure {
            return UserPrivileges.unknown.guarantee
        }
    }
}
