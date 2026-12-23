import DBCore
import DBLanguage
import Foundation

/// A session with a MongoDB server or a compatible one: Atlas, DocumentDB, FerretDB.
public actor MongoSession: DatabaseSession {
    public nonisolated let engine = Engine.mongodb
    public nonisolated let purpose: SessionPurpose
    public let serverInfo: ServerInfo

    let link: MongoLink
    /// `test` is what mongosh uses when the connection names none.
    private(set) var database: String

    /// Reads of the app that should never take long, so that a server that stopped answering is noticed.
    static let metadataTimeout = Duration.seconds(30)

    /// Opens one connection to `endpoint` and logs in. To find the right server first, see `MongoTopology.selectServer`.
    ///
    /// - Parameters:
    ///   - endpoint: Where to connect: a host of `config`, or the local end of a tunnel to it.
    ///   - tlsServerName: The host that the certificate must name.
    public static func connect(config: ConnectionConfig, purpose: SessionPurpose, endpoint: HostPort, tlsServerName: String,
                               connectTimeout: Duration) async throws -> MongoSession {
        let dialer = try MongoDialer(config: config, endpoint: endpoint, tlsServerName: tlsServerName, connectTimeout: connectTimeout)
        let link = MongoLink(dialer: dialer, connection: try await dialer.open(), purpose: purpose)
        do {
            let build = try await link.run(timeout: connectTimeout) { try await $0.call(["buildInfo": 1], database: "admin", .first, .harmless) }
            return MongoSession(link: link, purpose: purpose, database: config.database.flatMap { $0.isEmpty ? nil : $0 } ?? "test",
                                serverInfo: ServerInfo(buildInfo: build, host: config.primaryHost.host))
        } catch {
            await link.close()
            throw error
        }
    }

    private init(link: MongoLink, purpose: SessionPurpose, database: String, serverInfo: ServerInfo) {
        self.link = link
        self.purpose = purpose
        self.database = database
        self.serverInfo = serverInfo
    }

    public var currentDatabase: String? { database }
    public var isAlive: Bool { get async { await link.isAlive } }
    public func cancel() async { await link.cancel() }
    public func close() async { await link.close() }

    public func ping() async throws {
        _ = try await link.run(timeout: Self.metadataTimeout) { try await $0.call(["ping": 1], database: "admin", .first, .harmless) }
    }

    public func execute(_ text: String, options: ExecuteOptions) async throws -> [ResultSet] {
        let commands = purpose.isReadOnly ? [try MongoQueryParser.parse(text)] : try MongoQueryParser.parseAll(text)
        guard !commands.isEmpty else { throw DBError.syntax(message: "There is no command in this text.", position: nil) }
        let database = database
        var results = try await link.run(timeout: options.timeout) { operation in
            let runner = CommandRunner(operation: operation, database: database)
            var results: [ResultSet] = []
            for command in commands { results.append(try await runner.run(command, rowLimit: options.rowLimit)) }
            return results
        }
        // Once, however many reads there are.
        if let index = commands.firstIndex(where: { ReadOnlyGuard.violation(in: $0.body) == nil }), let notice = await link.readNotice {
            results[index].notices.append(notice)
        }
        return results
    }

    // MARK: Databases

    public func listDatabases() async throws -> [String] {
        let reply = try await link.run(timeout: Self.metadataTimeout) {
            try await $0.call(["listDatabases": 1, "nameOnly": true], database: "admin", .first, .harmless)
        }
        return (reply["databases"]?.arrayValue ?? []).compactMap { $0.documentValue?["name"]?.stringValue }.sorted()
    }

    /// The server creates databases when something is stored, so any valid name works.
    public func useDatabase(_ name: String) async throws {
        // https://www.mongodb.com/docs/manual/reference/limits/#naming-restrictions
        guard (1...63).contains(name.utf8.count), !name.contains(where: { "/\\. \"$\0".contains($0) }) else {
            throw DBError.unsupported("“\(name)” is not a valid database name.")
        }
        database = name
    }

    public func listSchemas() async throws -> [String] { [] }

    // MARK: Browsing

    public func browse(_ request: BrowseRequest) async throws -> ResultSet {
        let command = try BrowseQuery.find(request)
        let database = database
        var result = try await link.run { try await CommandRunner(operation: $0, database: database).documents(command) }
        if let notice = await link.readNotice { result.notices.append(notice) }
        return result
    }

    public func count(_ object: ObjectRef, filter: RowFilter) async throws -> RowCount {
        let filter = try BrowseQuery.filter(filter)
        let command = BrowseQuery.count(object, filter: filter)
        let database = database
        return try await link.run { operation in
            if filter.isEmpty {
                let reply = try await operation.call(command, database: database, .first, .harmless)
                // For a view there are no statistics: the server runs it and counts.
                return RowCount(value: Int(clamping: reply["n"]?.integerValue ?? 0), isEstimate: object.kind != .view)
            }
            // No document means that nothing matched.
            var total: Int64 = 0
            try await CommandRunner(operation: operation, database: database).forEachDocument(command) { total = $0["n"]?.integerValue ?? 0 }
            return RowCount(value: Int(clamping: total), isEstimate: false)
        }
    }
}

private extension ServerInfo {
    init(buildInfo: MongoDocument, host: String) {
        let host = host.lowercased()
        let compatible = buildInfo["ferretdb"]?.documentValue?["version"]?.stringValue ?? buildInfo["ferretdbVersion"]?.stringValue
        let product = if compatible != nil {
            "FerretDB"
        } else if host.hasSuffix(".docdb.amazonaws.com") || host.hasSuffix(".docdb-elastic.amazonaws.com") {
            "Amazon DocumentDB"
        } else if host.hasSuffix(".mongodb.net") {
            "MongoDB Atlas"
        } else {
            "MongoDB"
        }
        self.init(product: product, version: compatible ?? buildInfo["version"]?.stringValue ?? "unknown")
    }
}
